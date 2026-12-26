import { createHash } from 'node:crypto';
import {
  existsSync,
  lstatSync,
  readdirSync,
  realpathSync,
  rmdirSync,
  rmSync,
} from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join, resolve, sep } from 'node:path';
import { ignoreCleanupError } from './diagnostics.js';
import { isStrictlyWithinRoot, readRegularFileBoundedSync, writeFileAtomicSafeSync } from './safe-fs.js';

const SEGMENT_STORE_APP_ID = 1146310723; // 0x44535043 ('DSPC')
const SESSION_QUERY_APP_ID = 1146308689; // 'DSQI'
const HEX_64_RE = /^[a-f0-9]{64}$/i;
const ATTACHMENT_ID_SCAN_RE = /"(?:attachmentId|sha256)"\s*:\s*"(?:sha256:)?([a-f0-9]{64})"/gi;
const ATTACHMENT_PATH_SCAN_RE = /attachments\/v1\/(?:objects|file-objects|files|blobs)\/[a-f0-9]{2}\/([a-f0-9]{64})/gi;
const SAFE_SQL_IDENT_RE = /^[a-z][a-z0-9_]*$/;
const SAFE_ARCHIVE_NAME_RE = /^[A-Za-z0-9._-]+$/;
const MAX_COLD_ARCHIVE_COMPRESSED_BYTES = 16 * 1024 * 1024;
const MAX_COLD_ARCHIVE_DECOMPRESSED_BYTES = 32 * 1024 * 1024;
const MAX_FLAT_STORAGE_JSON_BYTES = 16 * 1024 * 1024;

let cachedSqliteMod = undefined;
let cachedZlibMod = undefined;

function getDatabaseSync() {
  if (cachedSqliteMod === undefined) {
    try {
      const req = createRequire(import.meta.url);
      cachedSqliteMod = req('node:sqlite') ?? null;
    } catch {
      cachedSqliteMod = null;
    }
  }
  return cachedSqliteMod?.DatabaseSync ?? null;
}

function getZstdDecompressSync() {
  if (cachedZlibMod === undefined) {
    try {
      const req = createRequire(import.meta.url);
      cachedZlibMod = req('node:zlib') ?? null;
    } catch {
      cachedZlibMod = null;
    }
  }
  return cachedZlibMod?.zstdDecompressSync ?? null;
}

function isSafeSid(sid) {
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

function sha256Hex(text) {
  return createHash('sha256').update(String(text)).digest('hex');
}

function safeRealpath(p) {
  if (typeof p !== 'string' || !p.trim()) return '';
  try {
    return realpathSync(p.trim());
  } catch {
    return resolve(p.trim());
  }
}

// Chat payloads are untrusted. They can mention unrelated sessions; only
// registry records, structural parent IDs and verified cwd can grant ownership.
function scanAttachmentDigests(text, { digestsOut = null } = {}) {
  if (!text || typeof text !== 'string') return;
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
}

function ownedCwd(cwd, root, otherRoots) {
  if (!root || !cwd || (cwd !== root && !cwd.startsWith(root + sep))) return false;
  try {
    if (!lstatSync(root).isDirectory() || realpathSync(root) !== root) return false;
    const real = realpathSync(cwd);
    return !otherRoots.has(real) && (real === root || real.startsWith(root + sep));
  } catch {
    // Missing paths, stale symlinks and similar names do not prove ownership.
    return false;
  }
}

function deleteMatchedDigests(text, remaining) {
  if (!text || !remaining || remaining.size === 0) return;
  const parts = [];
  for (const hex of remaining) {
    if (HEX_64_RE.test(hex)) parts.push(hex);
  }
  if (parts.length === 0) return;
  const re = new RegExp(parts.join('|'), 'gi');
  let m;
  while ((m = re.exec(text)) !== null) {
    remaining.delete(m[0].toLowerCase());
    if (remaining.size === 0) break;
  }
}

function isSafeArchiveSegment(name) {
  return (
    typeof name === 'string' &&
    name.length > 0 &&
    name.length <= 200 &&
    name !== '.' &&
    name !== '..' &&
    !name.includes('..') &&
    SAFE_ARCHIVE_NAME_RE.test(name)
  );
}

function resolveSafeColdArchivePath(archiveDir, archiveName) {
  if (!archiveDir || !isSafeArchiveSegment(archiveName)) return null;
  const root = resolve(archiveDir);
  const candidate = resolve(root, `${archiveName}.jsonl.zst`);
  return isStrictlyWithinRoot(candidate, root) ? candidate : null;
}

function decodeSqliteEventPayload(codec, data) {
  try {
    if (codec === 0 && typeof data === 'string') return data;
    if (codec === 0 && (Buffer.isBuffer(data) || data instanceof Uint8Array)) {
      return Buffer.from(data.buffer, data.byteOffset, data.byteLength).toString('utf8');
    }
    if (codec === 1 && data && typeof data !== 'string') {
      const decompress = getZstdDecompressSync();
      if (typeof decompress !== 'function') return '';
      const bytes = Buffer.isBuffer(data)
        ? data
        : Buffer.from(data.buffer, data.byteOffset, data.byteLength);
      return decompress(bytes, { maxOutputLength: MAX_COLD_ARCHIVE_DECOMPRESSED_BYTES }).toString('utf8');
    }
  } catch {
    return '';
  }
  return '';
}

function decodeColdArchiveTextSync(archiveFilePath) {
  if (!archiveFilePath) return '';
  try {
    const raw = readRegularFileBoundedSync(archiveFilePath, MAX_COLD_ARCHIVE_COMPRESSED_BYTES, { rejectEmpty: true });
    if (!raw) return '';
    const decompress = getZstdDecompressSync();
    if (typeof decompress !== 'function') return '';
    return decompress(raw, { maxOutputLength: MAX_COLD_ARCHIVE_DECOMPRESSED_BYTES }).toString('utf8');
  } catch {
    return '';
  }
}

function collectLiveSessionObjects(ctx) {
  const byId = new Map();
  if (!ctx || typeof ctx.get !== 'function') return byId;
  try {
    const sessionsSvc = ctx.get('sessions');
    const list = typeof sessionsSvc?.list === 'function'
      ? sessionsSvc.list()
      : (sessionsSvc?.store instanceof Map
          ? [...sessionsSvc.store.values()].map((e) => e?.session ?? e)
          : []);
    for (const s of list ?? []) {
      const id = String(s?.id ?? s?.header?.id ?? '').trim();
      if (id) byId.set(id, s);
    }
  } catch (err) {
    ignoreCleanupError(err);
  }
  try {
    const agentsSvc = ctx.get('agents');
    const agentEntries = agentsSvc instanceof Map
      ? [...agentsSvc.values()]
      : (agentsSvc?.store instanceof Map ? [...agentsSvc.store.values()] : []);
    for (const a of agentEntries) {
      const s = a?.session;
      const id = String(s?.id ?? s?.header?.id ?? a?.id ?? '').trim();
      if (id && s && !byId.has(id)) byId.set(id, s);
    }
  } catch (err) {
    ignoreCleanupError(err);
  }
  return byId;
}

/**
 * Harvests child subagent session IDs and attachment SHA-256 digests from live in-memory
 * DSH `Session` instances (`session.snapshotEvents()`) BEFORE tearing down agents/sessions.
 */
export function harvestLiveSessionsInMemory(
  ctx,
  {
    targetSids,
    discoveredWorkDir = '',
    otherLiveSids = new Set(),
    otherLiveWorkDirs = new Set(),
    digestsOut = null,
  } = {},
) {
  if (!ctx || !targetSids) return { harvestedDigests: new Set(), discoveredSids: new Set() };
  const harvestedDigests = new Set();
  const discoveredSids = new Set();
  const liveById = collectLiveSessionObjects(ctx);
  if (liveById.size === 0) return { harvestedDigests, discoveredSids };

  let changed = true;
  while (changed) {
    changed = false;
    for (const [id, session] of liveById.entries()) {
      if (targetSids.has(id) || otherLiveSids.has(id)) continue;
      const parentSid = String(session?.header?.parentSession ?? '').trim();
      const cwd = String(session?.header?.cwd ?? '').trim();
      const isChildByParent = Boolean(parentSid && targetSids.has(parentSid));
      if (isChildByParent || ownedCwd(cwd, discoveredWorkDir, otherLiveWorkDirs)) {
        if (isSafeSid(id)) {
          targetSids.add(id);
          discoveredSids.add(id);
          changed = true;
        }
      }
    }
  }

  for (const sid of targetSids) {
    const session = liveById.get(sid);
    if (!session) continue;
    let events = null;
    try {
      if (typeof session.snapshotEvents === 'function') {
        events = session.snapshotEvents();
      } else if (typeof session.readEvents === 'function') {
        events = session.readEvents();
      } else if (Array.isArray(session.log)) {
        events = session.log;
      }
    } catch {
      events = null;
    }
    if (!events) continue;
    let serialized = '';
    try {
      serialized = JSON.stringify(events);
    } catch {
      serialized = '';
    }
    if (!serialized) continue;
    scanAttachmentDigests(serialized, { digestsOut: harvestedDigests });
  }

  if (digestsOut) {
    for (const hex of harvestedDigests) digestsOut.add(hex);
  }
  return { harvestedDigests, discoveredSids };
}

/**
 * Cleanly stops, drains/closes write handles, and detaches target sessions from DSH's
 * in-memory `AgentRegistry` (`ctx.get('agents')`), `SessionStore` (`ctx.get('sessions')`),
 * and `SqliteSessionPersistence` writers so zero events remain in RAM and no delayed
 * `LiveWriteBuffer` flush writes to disk after SQLite/JSONL cleanup.
 */
export async function teardownLiveSessionsInMemoryAsync(ctx, targetSids) {
  if (!ctx || typeof ctx.get !== 'function' || !targetSids || targetSids.size === 0) return;

  let agentsSvc = null;
  let sessionsSvc = null;
  let persistence = null;
  try { agentsSvc = ctx.get('agents'); } catch { agentsSvc = null; }
  try { sessionsSvc = ctx.get('sessions'); } catch { sessionsSvc = null; }
  try { persistence = ctx.get('sessionPersistence'); } catch { persistence = null; }

  for (const sid of targetSids) {
    // 1. Dispose live agent scope (triggers DSH AgentLoop teardown: cancel -> whenIdle -> data.close -> detachAgent -> detachSession).
    try {
      const agent = typeof agentsSvc?.get === 'function' ? agentsSvc.get(sid) : null;
      if (agent) {
        if (typeof agent.cancel === 'function') {
          try { agent.cancel({ kind: 'disposed' }, { keepInbox: false }); } catch (err) { ignoreCleanupError(err); }
        }
        if (typeof agent.scope?.dispose === 'function') {
          await Promise.resolve(agent.scope.dispose()).catch(ignoreCleanupError);
        }
        if (typeof agent.whenIdle === 'function') {
          await Promise.resolve(agent.whenIdle()).catch(ignoreCleanupError);
        }
      }
    } catch (err) {
      ignoreCleanupError(err);
    }

    // 2. Fallback: close SessionData write handle & detach from SessionStore if still entered.
    try {
      const sess = typeof sessionsSvc?.get === 'function' ? sessionsSvc.get(sid) : null;
      if (typeof sess?.data?.close === 'function') {
        await Promise.resolve(sess.data.close()).catch(ignoreCleanupError);
      }
      const entry = sessionsSvc?.store instanceof Map ? sessionsSvc.store.get(sid) : null;
      if (entry && typeof entry.detach === 'function') {
        entry.detach();
      } else if (sessionsSvc?.store instanceof Map && sessionsSvc.store.has(sid)) {
        sessionsSvc.store.delete(sid);
      }
    } catch (err) {
      ignoreCleanupError(err);
    }

    // 3. Fallback: remove from AgentRegistry map if mock/legacy registry still holds it.
    try {
      if (agentsSvc?.store instanceof Map && agentsSvc.store.has(sid)) {
        agentsSvc.store.delete(sid);
      }
    } catch (err) {
      ignoreCleanupError(err);
    }

    // 4. Ensure SqliteStore writer handle, pendingCreates, chain cache, and route set are closed/cleared.
    try {
      const sqliteStore = persistence?.sqlite;
      const writer = sqliteStore?.writers instanceof Map ? sqliteStore.writers.get(sid) : null;
      if (writer && typeof writer.close === 'function') {
        await Promise.resolve(writer.close()).catch(ignoreCleanupError);
      }
      sqliteStore?.pendingCreates?.delete?.(sid);
      sqliteStore?.chains?.delete?.(sid);
      persistence?.publishedRoutes?.delete?.(sid);
    } catch (err) {
      ignoreCleanupError(err);
    }
  }
}

function listTableNames(db) {
  return new Set(
    db
      .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT GLOB 'sqlite_*'")
      .all()
      .map((r) => String(r.name)),
  );
}

function placeholders(count) {
  return Array.from({ length: count }, () => '?').join(', ');
}

/**
 * Core synchronous SQLite purge logic operating on an open `DatabaseSync` handle for
 * `<dshHome>/sessions/.segments/sessions.sqlite`.
 *
 * When `runTransaction` is supplied (e.g. bound to live `SqliteStore.transaction(db, fn)`),
 * writes execute inside the store's own transaction wrapper.
 */
function executeSqliteSegmentStorePurgeOnDb(
  db,
  {
    sqlitePath,
    targetSids,
    discoveredWorkDir = '',
    otherLiveSids = new Set(),
    otherLiveWorkDirs = new Set(),
    harvestedDigestsOut = null,
    runWriteTransaction = null,
  },
) {
  const result = {
    deletedSessions: 0,
    deletedSegments: 0,
    deletedEvents: 0,
    evictedArchives: [],
  };
  const appIdRow = db.prepare('PRAGMA application_id').get();
  const versionRow = db.prepare('PRAGMA user_version').get();
  const appId = Number(appIdRow?.application_id ?? 0);
  const version = Number(versionRow?.user_version ?? 0);
  if (appId !== SEGMENT_STORE_APP_ID || version < 1) {
    return result;
  }

  const tables = listTableNames(db);
  const archiveDir = `${sqlitePath}.cold`;

  // Schema v2 / v3 (`sessions`, `segments`, `segment_paths`, `events`, optional `cold_segments`)
  if (tables.has('sessions') && tables.has('segments') && tables.has('segment_paths') && tables.has('events')) {
    // 1. Fixed-point discovery of child sessions in `sessions` and attachment digest harvesting (never trust child IDs in payloads).
    const scannedSids = new Set();
    let changed = true;
    while (changed) {
      changed = false;
      const currentTargets = [...targetSids];
      if (currentTargets.length > 0) {
        const ph = placeholders(currentTargets.length);
        const childRows = db
          .prepare(`SELECT session_id FROM sessions WHERE parent_session IN (${ph})`)
          .all(...currentTargets);
        for (const r of childRows) {
          const cid = String(r.session_id ?? '').trim();
          if (isSafeSid(cid) && !targetSids.has(cid) && !otherLiveSids.has(cid)) {
            targetSids.add(cid);
            changed = true;
          }
        }
      }
      if (discoveredWorkDir) {
        const cwdRows = db.prepare('SELECT session_id, cwd FROM sessions WHERE cwd IS NOT NULL').all();
        for (const r of cwdRows) {
          const cid = String(r.session_id ?? '').trim();
          const rawCwd = String(r.cwd ?? '').trim();
          if (!cid || !rawCwd || targetSids.has(cid) || otherLiveSids.has(cid)) continue;
          if (isSafeSid(cid) && ownedCwd(rawCwd, discoveredWorkDir, otherLiveWorkDirs)) {
            targetSids.add(cid);
            changed = true;
          }
        }
      }

      for (const sid of [...targetSids]) {
        if (scannedSids.has(sid)) continue;
        scannedSids.add(sid);
        const eventRows = db
          .prepare(
            `SELECT e.codec, e.data
             FROM sessions s
             JOIN segment_paths m ON m.segment_id = s.head_segment_id
             JOIN events e ON e.segment_id = m.member_id AND e.seq < m.end_seq
             WHERE s.session_id = ?`,
          )
          .all(sid);
        let sawColdCodec = false;
        for (const ev of eventRows) {
          if (Number(ev.codec) === 254) {
            sawColdCodec = true;
            continue;
          }
          const text = decodeSqliteEventPayload(Number(ev.codec), ev.data);
          if (text) {
            scanAttachmentDigests(text, {
              digestsOut: harvestedDigestsOut,
            });
          }
        }
        if (sawColdCodec && tables.has('cold_segments')) {
          const coldRows = db
            .prepare(
              `SELECT c.archive
               FROM sessions s
               JOIN segment_paths m ON m.segment_id = s.head_segment_id
               JOIN cold_segments c ON c.segment_id = m.member_id
               WHERE s.session_id = ?`,
            )
            .all(sid);
          for (const cr of coldRows) {
            const archivePath = resolveSafeColdArchivePath(archiveDir, cr.archive);
            if (archivePath) {
              const coldText = decodeColdArchiveTextSync(archivePath);
              if (coldText) {
                scanAttachmentDigests(coldText, {
                  digestsOut: harvestedDigestsOut,
                });
              }
            }
          }
        }
      }
    }

    const targetList = [...targetSids];
    if (targetList.length === 0) return result;
    const targetPh = placeholders(targetList.length);
    const matchingSessions = db
      .prepare(`SELECT session_id, head_segment_id FROM sessions WHERE session_id IN (${targetPh})`)
      .all(...targetList);
    if (matchingSessions.length === 0) {
      return result;
    }

    // 2. Determine derived tables to clean alongside `events`.
    const derivedTableNames = new Set();
    for (const builtin of ['llm_calls', 'tool_calls', 'tool_results', 'compactions']) {
      if (tables.has(builtin)) derivedTableNames.add(builtin);
    }
    if (tables.has('derived_tables')) {
      try {
        for (const r of db.prepare('SELECT name FROM derived_tables').all()) {
          const dtName = String(r?.name ?? '');
          if (SAFE_SQL_IDENT_RE.test(dtName) && tables.has(dtName)) {
            derivedTableNames.add(dtName);
          }
        }
      } catch (err) {
        ignoreCleanupError(err);
      }
    }

    // 3. Atomically delete `sessions` rows and any unshared segments/events/cold_segments/derived rows.
    const writeFn = () => {
      const candidateSegIds = new Set(
        db
          .prepare(
            `SELECT DISTINCT m.member_id AS segment_id
             FROM sessions s
             JOIN segment_paths m ON m.segment_id = s.head_segment_id
             WHERE s.session_id IN (${targetPh})`,
          )
          .all(...targetList)
          .map((r) => Number(r.segment_id)),
      );
      const survivingSegIds = new Set(
        db
          .prepare(
            `SELECT DISTINCT m.member_id AS segment_id
             FROM sessions s
             JOIN segment_paths m ON m.segment_id = s.head_segment_id
             WHERE s.session_id NOT IN (${targetPh})`,
          )
          .all(...targetList)
          .map((r) => Number(r.segment_id)),
      );

      const deletableSegSet = new Set();
      for (const segId of candidateSegIds) {
        if (!survivingSegIds.has(segId)) deletableSegSet.add(segId);
      }

      // Guard against any non-deleted segment having `parent_id` pointing into `deletableSegSet`.
      if (deletableSegSet.size > 0) {
        const allSegs = db.prepare('SELECT segment_id, parent_id FROM segments').all();
        let pruned = true;
        while (pruned) {
          pruned = false;
          for (const seg of allSegs) {
            const sidNum = Number(seg.segment_id);
            const pidNum = seg.parent_id == null ? null : Number(seg.parent_id);
            if (!deletableSegSet.has(sidNum) && pidNum !== null && deletableSegSet.has(pidNum)) {
              deletableSegSet.delete(pidNum);
              pruned = true;
            }
          }
        }
      }

      const savedTriggers = db
        .prepare(
          "SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND name IN ('events_no_delete', 'paths_no_delete')",
        )
        .all()
        .filter((r) => typeof r.sql === 'string' && r.sql.trim().length > 0);

      db.exec('PRAGMA defer_foreign_keys = ON');
      db.exec('DROP TRIGGER IF EXISTS events_no_delete');
      db.exec('DROP TRIGGER IF EXISTS paths_no_delete');

      try {
        result.deletedSessions = Number(
          db.prepare(`DELETE FROM sessions WHERE session_id IN (${targetPh})`).run(...targetList).changes ?? 0,
        );

        const deletableSegs = [...deletableSegSet].sort((a, b) => b - a);
        if (deletableSegs.length > 0) {
          const segPh = placeholders(deletableSegs.length);
          if (tables.has('cold_segments')) {
            const coldRows = db
              .prepare(`SELECT archive FROM cold_segments WHERE segment_id IN (${segPh})`)
              .all(...deletableSegs);
            for (const cr of coldRows) {
              if (resolveSafeColdArchivePath(archiveDir, cr.archive)) {
                result.evictedArchives.push(cr.archive);
              }
            }
            db.prepare(`DELETE FROM cold_segments WHERE segment_id IN (${segPh})`).run(...deletableSegs);
          }
          for (const dt of derivedTableNames) {
            db.prepare(`DELETE FROM "${dt}" WHERE segment_id IN (${segPh})`).run(...deletableSegs);
          }
          result.deletedEvents = Number(
            db.prepare(`DELETE FROM events WHERE segment_id IN (${segPh})`).run(...deletableSegs).changes ?? 0,
          );
          db.prepare(
            `DELETE FROM segment_paths WHERE segment_id IN (${segPh}) OR member_id IN (${segPh})`,
          ).run(...deletableSegs, ...deletableSegs);

          const delSegStmt = db.prepare('DELETE FROM segments WHERE segment_id = ?');
          for (const segId of deletableSegs) {
            result.deletedSegments += Number(delSegStmt.run(segId).changes ?? 0);
          }
        }
      } finally {
        for (const trig of savedTriggers) {
          db.exec(trig.sql);
        }
      }
    };

    if (typeof runWriteTransaction === 'function') {
      runWriteTransaction(writeFn);
    } else {
      db.exec('BEGIN IMMEDIATE');
      try {
        writeFn();
        db.exec('COMMIT');
      } catch (err) {
        try { if (db.isTransaction) db.exec('ROLLBACK'); } catch (rbErr) { ignoreCleanupError(rbErr); }
        throw err;
      }
    }

    try {
      db.exec('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (err) {
      ignoreCleanupError(err);
    }
    return result;
  }

  // Legacy schema v1 (`traces`, `frames`, `segments`, `segment_ancestors`)
  if (tables.has('traces') && tables.has('frames') && tables.has('segments')) {
    const targetList = [...targetSids];
    if (targetList.length === 0) return result;
    const targetPh = placeholders(targetList.length);
    const matching = db
      .prepare(`SELECT trace_uuid, tail_segment_uuid FROM traces WHERE trace_uuid IN (${targetPh})`)
      .all(...targetList);
    if (matching.length === 0) return result;

    const decompress = getZstdDecompressSync();
    for (const row of matching) {
      const segUuid = String(row.tail_segment_uuid ?? '');
      if (!segUuid) continue;
      const frameRows = db
        .prepare('SELECT codec, payload FROM frames WHERE segment_uuid = ?')
        .all(segUuid);
      for (const fr of frameRows) {
        try {
          const bytes = Number(fr.codec) === 1 && typeof decompress === 'function'
            ? decompress(fr.payload, { maxOutputLength: MAX_COLD_ARCHIVE_DECOMPRESSED_BYTES })
            : fr.payload;
          const text = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString('utf8');
          scanAttachmentDigests(text, { digestsOut: harvestedDigestsOut });
        } catch (err) {
          ignoreCleanupError(err);
        }
      }
    }

    const writeV1 = () => {
      const savedTriggers = db
        .prepare(
          "SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND name IN ('frames_no_delete', 'ancestors_no_delete')",
        )
        .all()
        .filter((r) => typeof r.sql === 'string' && r.sql.trim().length > 0);
      db.exec('PRAGMA defer_foreign_keys = ON');
      db.exec('DROP TRIGGER IF EXISTS frames_no_delete');
      db.exec('DROP TRIGGER IF EXISTS ancestors_no_delete');
      try {
        result.deletedSessions = Number(
          db.prepare(`DELETE FROM traces WHERE trace_uuid IN (${targetPh})`).run(...targetList).changes ?? 0,
        );
        const unsharedSegs = matching
          .map((m) => String(m.tail_segment_uuid))
          .filter(
            (u) =>
              u &&
              !db.prepare('SELECT 1 FROM traces WHERE tail_segment_uuid = ? LIMIT 1').get(u) &&
              !db.prepare('SELECT 1 FROM segments WHERE parent_segment_uuid = ? LIMIT 1').get(u),
          );
        if (unsharedSegs.length > 0) {
          const segPh = placeholders(unsharedSegs.length);
          db.prepare(`DELETE FROM frames WHERE segment_uuid IN (${segPh})`).run(...unsharedSegs);
          if (tables.has('segment_ancestors')) {
            db.prepare(
              `DELETE FROM segment_ancestors WHERE segment_uuid IN (${segPh}) OR ancestor_uuid IN (${segPh})`,
            ).run(...unsharedSegs, ...unsharedSegs);
          }
          db.prepare(`DELETE FROM segments WHERE segment_uuid IN (${segPh})`).run(...unsharedSegs);
        }
      } finally {
        for (const trig of savedTriggers) db.exec(trig.sql);
      }
    };

    if (typeof runWriteTransaction === 'function') {
      runWriteTransaction(writeV1);
    } else {
      db.exec('BEGIN IMMEDIATE');
      try {
        writeV1();
        db.exec('COMMIT');
      } catch (err) {
        try { if (db.isTransaction) db.exec('ROLLBACK'); } catch (rbErr) { ignoreCleanupError(rbErr); }
        throw err;
      }
    }
    try { db.exec('PRAGMA wal_checkpoint(TRUNCATE)'); } catch (err) { ignoreCleanupError(err); }
  }

  return result;
}

function removeSegmentRoutingAndLockArtifactsSync(dshHome, sqlitePath, targetSids, evictedArchives = [], persistence = null) {
  if (!dshHome || !targetSids || targetSids.size === 0) return;
  const segmentsDir = sqlitePath ? dirname(sqlitePath) : join(dshHome, 'sessions', '.segments');
  const effectiveSqlitePath = sqlitePath || join(segmentsDir, 'sessions.sqlite');
  const realSqlitePath = existsSync(effectiveSqlitePath)
    ? safeRealpath(effectiveSqlitePath)
    : effectiveSqlitePath;
  const sessionLocksRoot = `${realSqlitePath}.session-locks`;
  const coldDir = `${effectiveSqlitePath}.cold`;

  for (const sid of targetSids) {
    if (!sid) continue;
    const sidHash = sha256Hex(sid);
    persistence?.publishedRoutes?.delete?.(sid);
    persistence?.sqlite?.chains?.delete?.(sid);
    persistence?.sqlite?.pendingCreates?.delete?.(sid);
    try {
      rmSync(join(segmentsDir, `${sidHash}.json`), { force: true });
    } catch (err) {
      ignoreCleanupError(err);
    }
    for (const locksBase of new Set([sessionLocksRoot, `${effectiveSqlitePath}.session-locks`])) {
      try {
        rmSync(join(locksBase, sidHash), { recursive: true, force: true });
      } catch (err) {
        ignoreCleanupError(err);
      }
      try {
        rmdirSync(locksBase);
      } catch (err) {
        ignoreCleanupError(err);
      }
    }
  }

  let coldDirSafe = false;
  try {
    coldDirSafe = lstatSync(coldDir).isDirectory();
  } catch {
    coldDirSafe = false;
  }
  if (coldDirSafe) {
    for (const archive of evictedArchives) {
      const archivePath = resolveSafeColdArchivePath(coldDir, archive);
      if (!archivePath) continue;
      try {
        rmSync(archivePath, { force: true });
      } catch (err) {
        ignoreCleanupError(err);
      }
    }
    try {
      rmdirSync(coldDir);
    } catch (err) {
      ignoreCleanupError(err);
    }
  }
}

/**
 * Purges `targetSids` (and any discovered child sessions) from DSH 0.3.0+ SQLite segment
 * persistence (`<dshHome>/sessions/.segments/sessions.sqlite`), reusing the live in-process
 * `SqliteSessionPersistence` connection when mounted.
 */
export async function purgeSqlitePersistenceAsync({
  dshHome,
  ctx = null,
  targetSids,
  discoveredWorkDir = '',
  otherLiveSids = new Set(),
  otherLiveWorkDirs = new Set(),
} = {}) {
  const harvestedDigests = new Set();
  if (!dshHome || !targetSids || targetSids.size === 0) {
    return { harvestedDigests, deletedSessions: 0 };
  }

  let persistence = null;
  try { persistence = ctx?.get?.('sessionPersistence') ?? null; } catch { persistence = null; }
  const sqliteStore = persistence?.sqlite ?? null;
  const sqlitePath = sqliteStore?.path || join(dshHome, 'sessions', '.segments', 'sessions.sqlite');

  let stats = { deletedSessions: 0, deletedSegments: 0, deletedEvents: 0, evictedArchives: [] };

  try {
    if (sqliteStore && sqliteStore.closing === undefined && typeof sqliteStore.database === 'function') {
      const hasDb = sqliteStore.ready !== undefined || existsSync(sqlitePath);
      if (hasDb) {
        if (typeof sqliteStore.waitForCompaction === 'function') {
          await sqliteStore.waitForCompaction();
        }
        const db = await sqliteStore.database();
        stats = executeSqliteSegmentStorePurgeOnDb(db, {
          sqlitePath,
          targetSids,
          discoveredWorkDir,
          otherLiveSids,
          otherLiveWorkDirs,
          harvestedDigestsOut: harvestedDigests,
          runWriteTransaction:
            typeof sqliteStore.transaction === 'function'
              ? (fn) => sqliteStore.transaction(db, fn)
              : null,
        });
      }
    } else if (existsSync(sqlitePath)) {
      const DatabaseSync = getDatabaseSync();
      if (DatabaseSync) {
        const db = new DatabaseSync(sqlitePath, { timeout: 2500 });
        try {
          stats = executeSqliteSegmentStorePurgeOnDb(db, {
            sqlitePath,
            targetSids,
            discoveredWorkDir,
            otherLiveSids,
            otherLiveWorkDirs,
            harvestedDigestsOut: harvestedDigests,
          });
        } finally {
          try { db.close(); } catch (err) { ignoreCleanupError(err); }
        }
      }
    }
  } catch (err) {
    ignoreCleanupError(err);
  }

  removeSegmentRoutingAndLockArtifactsSync(
    dshHome,
    sqlitePath,
    targetSids,
    stats.evictedArchives,
    persistence,
  );

  return { harvestedDigests, deletedSessions: stats.deletedSessions };
}

/**
 * Synchronous counterpart for `process.exit` and `sweepOrphanedOnBoot`.
 */
export function purgeSqlitePersistenceSync({
  dshHome,
  targetSids,
  discoveredWorkDir = '',
  otherLiveSids = new Set(),
  otherLiveWorkDirs = new Set(),
} = {}) {
  const harvestedDigests = new Set();
  if (!dshHome || !targetSids || targetSids.size === 0) {
    return { harvestedDigests, deletedSessions: 0 };
  }
  const sqlitePath = join(dshHome, 'sessions', '.segments', 'sessions.sqlite');
  let stats = { deletedSessions: 0, deletedSegments: 0, deletedEvents: 0, evictedArchives: [] };

  if (existsSync(sqlitePath)) {
    const DatabaseSync = getDatabaseSync();
    if (DatabaseSync) {
      let db = null;
      try {
        db = new DatabaseSync(sqlitePath, { timeout: 1500 });
        stats = executeSqliteSegmentStorePurgeOnDb(db, {
          sqlitePath,
          targetSids,
          discoveredWorkDir,
          otherLiveSids,
          otherLiveWorkDirs,
          harvestedDigestsOut: harvestedDigests,
        });
      } catch (err) {
        ignoreCleanupError(err);
      } finally {
        try { db?.close(); } catch (err) { ignoreCleanupError(err); }
      }
    }
  }

  removeSegmentRoutingAndLockArtifactsSync(dshHome, sqlitePath, targetSids, stats.evictedArchives, null);
  return { harvestedDigests, deletedSessions: stats.deletedSessions };
}

function scanSurvivingSqliteEventsOnDb(db, sqlitePath, remaining, excludedSids) {
  if (!remaining || remaining.size === 0) return;
  const appId = Number(db.prepare('PRAGMA application_id').get()?.application_id ?? 0);
  if (appId !== SEGMENT_STORE_APP_ID) return;
  const tables = listTableNames(db);
  if (!tables.has('sessions') || !tables.has('segment_paths') || !tables.has('events')) return;

  const excludedList = [...(excludedSids ?? [])];
  const rows = excludedList.length > 0
    ? db
        .prepare(
          `SELECT DISTINCT m.member_id AS segment_id
           FROM sessions s
           JOIN segment_paths m ON m.segment_id = s.head_segment_id
           WHERE s.session_id NOT IN (${placeholders(excludedList.length)})`,
        )
        .all(...excludedList)
    : db
        .prepare(
          `SELECT DISTINCT m.member_id AS segment_id
           FROM sessions s
           JOIN segment_paths m ON m.segment_id = s.head_segment_id`,
        )
        .all();

  if (rows.length === 0) return;
  const archiveDir = `${sqlitePath}.cold`;
  const hasCold = tables.has('cold_segments');
  const evStmt = db.prepare('SELECT codec, data FROM events WHERE segment_id = ?');
  const coldStmt = hasCold ? db.prepare('SELECT archive FROM cold_segments WHERE segment_id = ?') : null;

  for (const r of rows) {
    if (remaining.size === 0) break;
    const segId = Number(r.segment_id);
    let sawCold = false;
    for (const ev of evStmt.all(segId)) {
      if (remaining.size === 0) break;
      if (Number(ev.codec) === 254) {
        sawCold = true;
        continue;
      }
      const text = decodeSqliteEventPayload(Number(ev.codec), ev.data);
      if (text) deleteMatchedDigests(text, remaining);
    }
    if (sawCold && coldStmt && remaining.size > 0) {
      const cr = coldStmt.get(segId);
      const archivePath = resolveSafeColdArchivePath(archiveDir, cr?.archive);
      if (archivePath) {
        const coldText = decodeColdArchiveTextSync(archivePath);
        if (coldText) deleteMatchedDigests(coldText, remaining);
      }
    }
  }
}

export async function filterSurvivingSqliteAttachmentDigestsAsync({ dshHome, ctx = null, remaining, excludedSids } = {}) {
  if (!dshHome || !remaining || remaining.size === 0) return;
  let persistence = null;
  try { persistence = ctx?.get?.('sessionPersistence') ?? null; } catch { persistence = null; }
  const sqliteStore = persistence?.sqlite ?? null;
  const sqlitePath = sqliteStore?.path || join(dshHome, 'sessions', '.segments', 'sessions.sqlite');

  try {
    if (sqliteStore && sqliteStore.closing === undefined && sqliteStore.ready !== undefined && typeof sqliteStore.database === 'function') {
      const db = await sqliteStore.database();
      scanSurvivingSqliteEventsOnDb(db, sqlitePath, remaining, excludedSids);
      return;
    }
    if (existsSync(sqlitePath)) {
      const DatabaseSync = getDatabaseSync();
      if (!DatabaseSync) return;
      const db = new DatabaseSync(sqlitePath, { timeout: 1500 });
      try {
        scanSurvivingSqliteEventsOnDb(db, sqlitePath, remaining, excludedSids);
      } finally {
        try { db.close(); } catch (err) { ignoreCleanupError(err); }
      }
    }
  } catch (err) {
    ignoreCleanupError(err);
  }
}

export function filterSurvivingSqliteAttachmentDigestsSync({ dshHome, remaining, excludedSids } = {}) {
  if (!dshHome || !remaining || remaining.size === 0) return;
  const sqlitePath = join(dshHome, 'sessions', '.segments', 'sessions.sqlite');
  if (!existsSync(sqlitePath)) return;
  const DatabaseSync = getDatabaseSync();
  if (!DatabaseSync) return;
  let db = null;
  try {
    db = new DatabaseSync(sqlitePath, { timeout: 1500 });
    scanSurvivingSqliteEventsOnDb(db, sqlitePath, remaining, excludedSids);
  } catch (err) {
    ignoreCleanupError(err);
  } finally {
    try { db?.close(); } catch (err) { ignoreCleanupError(err); }
  }
}

function isRegularSqliteFileNoFollow(dshHome) {
  try {
    let cur = dshHome;
    for (const seg of ['', 'sessions', '.segments']) {
      cur = join(cur, seg);
      const st = lstatSync(cur, { throwIfNoEntry: false });
      if (!st) return { exists: false, safe: true, path: join(dshHome, 'sessions', '.segments', 'sessions.sqlite') };
      if (st.isSymbolicLink() || !st.isDirectory()) return { exists: true, safe: false, path: cur };
    }
    const sqlitePath = join(dshHome, 'sessions', '.segments', 'sessions.sqlite');
    const st = lstatSync(sqlitePath, { throwIfNoEntry: false });
    if (!st) return { exists: false, safe: true, path: sqlitePath };
    if (st.isSymbolicLink() || !st.isFile()) return { exists: true, safe: false, path: sqlitePath };
    return { exists: true, safe: true, path: sqlitePath };
  } catch {
    return { exists: true, safe: false, path: join(dshHome, 'sessions', '.segments', 'sessions.sqlite') };
  }
}

/**
 * Lists all session IDs currently stored in `<dshHome>/sessions/.segments/sessions.sqlite`.
 * Returns `{ readable, hasDb, sessionIds }`. When `sessions.sqlite` exists but cannot be
 * safely opened/queried, `readable` is `false` so callers never mistake unreadability for absence.
 */
export function listPersistedSqliteSessionIdsSync({ dshHome } = {}) {
  const sessionIds = new Set();
  if (!dshHome) return { readable: false, hasDb: false, sessionIds };
  const probe = isRegularSqliteFileNoFollow(dshHome);
  if (!probe.safe) return { readable: false, hasDb: probe.exists, sessionIds };
  if (!probe.exists) return { readable: true, hasDb: false, sessionIds };
  const DatabaseSync = getDatabaseSync();
  if (!DatabaseSync) return { readable: false, hasDb: true, sessionIds };
  let db = null;
  try {
    db = new DatabaseSync(probe.path, { timeout: 1500 });
    const appId = Number(db.prepare('PRAGMA application_id').get()?.application_id ?? 0);
    if (appId !== SEGMENT_STORE_APP_ID) {
      return { readable: false, hasDb: true, sessionIds };
    }
    const tables = listTableNames(db);
    if (tables.has('sessions')) {
      for (const row of db.prepare('SELECT session_id FROM sessions').all()) {
        const sid = String(row?.session_id ?? '').trim();
        if (sid) sessionIds.add(sid);
      }
      return { readable: true, hasDb: true, sessionIds };
    }
    if (tables.has('traces')) {
      for (const row of db.prepare('SELECT trace_uuid FROM traces').all()) {
        const sid = String(row?.trace_uuid ?? '').trim();
        if (sid) sessionIds.add(sid);
      }
      return { readable: true, hasDb: true, sessionIds };
    }
    return { readable: true, hasDb: true, sessionIds };
  } catch (err) {
    ignoreCleanupError(err);
    return { readable: false, hasDb: true, sessionIds };
  } finally {
    try { db?.close(); } catch (err) { ignoreCleanupError(err); }
  }
}

/**
 * Collects all attachment SHA-256 digests referenced by surviving sessions in
 * `<dshHome>/sessions/.segments/sessions.sqlite`.
 * Returns `{ readable, digests }` so callers can bail out conservatively if SQLite is unreadable.
 */
export function collectSurvivingSqliteAttachmentDigestsSync({ dshHome, excludedSids = null } = {}) {
  const digests = new Set();
  if (!dshHome) return { readable: false, digests };
  const probe = isRegularSqliteFileNoFollow(dshHome);
  if (!probe.safe) return { readable: false, digests };
  if (!probe.exists) return { readable: true, digests };
  const DatabaseSync = getDatabaseSync();
  if (!DatabaseSync) return { readable: false, digests };
  let db = null;
  try {
    db = new DatabaseSync(probe.path, { timeout: 1500 });
    const appId = Number(db.prepare('PRAGMA application_id').get()?.application_id ?? 0);
    if (appId !== SEGMENT_STORE_APP_ID) return { readable: false, digests };
    const tables = listTableNames(db);
    if (tables.has('sessions') && tables.has('segment_paths') && tables.has('events')) {
      const excludedList = [...(excludedSids ?? [])];
      const rows = excludedList.length > 0
        ? db
            .prepare(
              `SELECT DISTINCT m.member_id AS segment_id
               FROM sessions s
               JOIN segment_paths m ON m.segment_id = s.head_segment_id
               WHERE s.session_id NOT IN (${placeholders(excludedList.length)})`,
            )
            .all(...excludedList)
        : db
            .prepare(
              `SELECT DISTINCT m.member_id AS segment_id
               FROM sessions s
               JOIN segment_paths m ON m.segment_id = s.head_segment_id`,
            )
            .all();
      const archiveDir = `${probe.path}.cold`;
      const hasCold = tables.has('cold_segments');
      const evStmt = db.prepare('SELECT codec, data FROM events WHERE segment_id = ?');
      const coldStmt = hasCold ? db.prepare('SELECT archive FROM cold_segments WHERE segment_id = ?') : null;
      for (const r of rows) {
        const segId = Number(r.segment_id);
        let sawCold = false;
        for (const ev of evStmt.all(segId)) {
          if (Number(ev.codec) === 254) {
            sawCold = true;
            continue;
          }
          const text = decodeSqliteEventPayload(Number(ev.codec), ev.data);
          if (text) scanAttachmentDigests(text, { digestsOut: digests });
        }
        if (sawCold && coldStmt) {
          const cr = coldStmt.get(segId);
          const archivePath = resolveSafeColdArchivePath(archiveDir, cr?.archive);
          if (archivePath) {
            const coldText = decodeColdArchiveTextSync(archivePath);
            if (coldText) scanAttachmentDigests(coldText, { digestsOut: digests });
          }
        }
      }
      return { readable: true, digests };
    }
    if (tables.has('traces') && tables.has('frames')) {
      const excludedSet = new Set(excludedSids ?? []);
      const decompress = getZstdDecompressSync();
      const traces = db.prepare('SELECT trace_uuid, tail_segment_uuid FROM traces').all();
      const frameStmt = db.prepare('SELECT codec, payload FROM frames WHERE segment_uuid = ?');
      for (const row of traces) {
        if (excludedSet.has(String(row.trace_uuid ?? ''))) continue;
        const segUuid = String(row.tail_segment_uuid ?? '');
        if (!segUuid) continue;
        for (const fr of frameStmt.all(segUuid)) {
          try {
            const bytes = Number(fr.codec) === 1 && typeof decompress === 'function'
              ? decompress(fr.payload, { maxOutputLength: MAX_COLD_ARCHIVE_DECOMPRESSED_BYTES })
              : fr.payload;
            const text = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString('utf8');
            scanAttachmentDigests(text, { digestsOut: digests });
          } catch (err) {
            ignoreCleanupError(err);
          }
        }
      }
      return { readable: true, digests };
    }
    return { readable: true, digests };
  } catch (err) {
    ignoreCleanupError(err);
    return { readable: false, digests };
  } finally {
    try { db?.close(); } catch (err) { ignoreCleanupError(err); }
  }
}

function purgeQueryIndexOnDb(db, targetSids, { includeTempLive = false } = {}) {
  const appId = Number(db.prepare('PRAGMA application_id').get()?.application_id ?? 0);
  if (appId !== SESSION_QUERY_APP_ID) return false;
  const tables = listTableNames(db);
  let touched = false;
  db.exec('BEGIN IMMEDIATE');
  try {
    for (const sid of targetSids) {
      if (tables.has('persisted_docs')) {
        const c1 = db.prepare('DELETE FROM persisted_docs WHERE session_id = ?').run(sid).changes;
        if (c1 > 0) touched = true;
      }
      if (tables.has('persisted_sessions')) {
        const c2 = db.prepare('DELETE FROM persisted_sessions WHERE id = ?').run(sid).changes;
        if (c2 > 0) touched = true;
      }
      if (includeTempLive) {
        try {
          const c3 = db.prepare('DELETE FROM temp.live_docs WHERE session_id = ?').run(sid).changes;
          const c4 = db.prepare('DELETE FROM temp.live_sessions WHERE id = ?').run(sid).changes;
          if (c3 > 0 || c4 > 0) touched = true;
        } catch {
          // Connection-local temp schema not initialized on this connection.
        }
      }
    }
    if (touched && tables.has('search_state')) {
      db.prepare('UPDATE search_state SET global_generation = global_generation + 1 WHERE singleton = 1').run();
    }
    db.exec('COMMIT');
  } catch (err) {
    try { if (db.isTransaction) db.exec('ROLLBACK'); } catch (rbErr) { ignoreCleanupError(rbErr); }
    throw err;
  }
  try { db.exec('PRAGMA wal_checkpoint(TRUNCATE)'); } catch (err) { ignoreCleanupError(err); }
  return touched;
}

function discoverOnDiskQuerySqlitePaths(dshHome) {
  const found = new Set();
  if (!dshHome) return found;
  const scanDirs = [
    dshHome,
    join(dshHome, 'sessions'),
    join(dshHome, 'sessions', '.segments'),
    join(dshHome, 'storages'),
    join(dshHome, 'cache'),
  ];
  for (const dir of scanDirs) {
    let entries = [];
    try {
      if (existsSync(dir)) entries = readdirSync(dir, { withFileTypes: true });
    } catch {
      entries = [];
    }
    for (const ent of entries) {
      if (!ent.isFile()) continue;
      if (!/\.(?:sqlite|sqlite3|db)$/i.test(ent.name)) continue;
      if (ent.name === 'sessions.sqlite') continue;
      found.add(join(dir, ent.name));
    }
  }
  return found;
}

/**
 * Purges `targetSids` from DSH 0.3.0+ SQLite FTS5 session query index (`ctx.get('sessionQuery')`
 * and any on-disk derived search index).
 */
export async function purgeSqliteQueryIndexAsync({ dshHome, ctx = null, targetSids } = {}) {
  if (!targetSids || targetSids.size === 0) return;
  let queryEngine = null;
  try { queryEngine = ctx?.get?.('sessionQuery') ?? null; } catch { queryEngine = null; }

  const handledPaths = new Set();
  if (queryEngine && !queryEngine._closed) {
    const cfgPath = typeof queryEngine.config?.path === 'string' && queryEngine.config.path !== ':memory:'
      ? resolve(queryEngine.config.path)
      : '';
    if (cfgPath) handledPaths.add(cfgPath);

    const runOnEngine = async () => {
      if (queryEngine._db) {
        const touched = purgeQueryIndexOnDb(queryEngine._db, targetSids, { includeTempLive: true });
        if (touched && typeof queryEngine._globalGeneration === 'number') {
          queryEngine._globalGeneration += 1;
        }
      } else if (cfgPath && existsSync(cfgPath)) {
        const DatabaseSync = getDatabaseSync();
        if (DatabaseSync) {
          const db = new DatabaseSync(cfgPath, { timeout: 1500 });
          try {
            purgeQueryIndexOnDb(db, targetSids, { includeTempLive: false });
          } finally {
            try { db.close(); } catch (err) { ignoreCleanupError(err); }
          }
        }
      }
    };

    try {
      if (typeof queryEngine._serialized === 'function') {
        await queryEngine._serialized(undefined, runOnEngine);
      } else {
        await runOnEngine();
      }
    } catch (err) {
      ignoreCleanupError(err);
    }
  }

  // Also check any other on-disk derived query index files under `dshHome`.
  const DatabaseSync = getDatabaseSync();
  if (!DatabaseSync || !dshHome) return;
  for (const candidatePath of discoverOnDiskQuerySqlitePaths(dshHome)) {
    const abs = resolve(candidatePath);
    if (handledPaths.has(abs)) continue;
    let db = null;
    try {
      db = new DatabaseSync(abs, { timeout: 1000 });
      purgeQueryIndexOnDb(db, targetSids, { includeTempLive: false });
    } catch (err) {
      ignoreCleanupError(err);
    } finally {
      try { db?.close(); } catch (err) { ignoreCleanupError(err); }
    }
  }
}

export function purgeSqliteQueryIndexSync({ dshHome, targetSids } = {}) {
  if (!dshHome || !targetSids || targetSids.size === 0) return;
  const DatabaseSync = getDatabaseSync();
  if (!DatabaseSync) return;
  for (const candidatePath of discoverOnDiskQuerySqlitePaths(dshHome)) {
    let db = null;
    try {
      db = new DatabaseSync(candidatePath, { timeout: 1000 });
      purgeQueryIndexOnDb(db, targetSids, { includeTempLive: false });
    } catch (err) {
      ignoreCleanupError(err);
    } finally {
      try { db?.close(); } catch (err) { ignoreCleanupError(err); }
    }
  }
}

/**
 * Purges oversized tool-output spill directories (`<spillRoot>/session-<sha256(sid).slice(0, 12)>`)
 * created by `@deepseek-ai/dsh-spill-local`.
 */
export function purgeToolSpillsSync({ ctx = null, targetSids } = {}) {
  if (!targetSids || targetSids.size === 0) return 0;
  const spillDirNames = new Set();
  for (const sid of targetSids) {
    if (!sid) continue;
    spillDirNames.add(`session-${sha256Hex(sid).slice(0, 12)}`);
  }
  if (spillDirNames.size === 0) return 0;

  const spillRoots = new Set();
  try {
    const liveSpillRoot = ctx?.get?.('spill')?.root;
    if (typeof liveSpillRoot === 'string' && liveSpillRoot.trim()) {
      spillRoots.add(liveSpillRoot.trim());
    }
  } catch (err) {
    ignoreCleanupError(err);
  }
  try {
    const osTmp = tmpdir();
    for (const ent of readdirSync(osTmp, { withFileTypes: true })) {
      if (ent.isDirectory() && ent.name.startsWith('dsh-spill-')) {
        spillRoots.add(join(osTmp, ent.name));
      }
    }
  } catch (err) {
    ignoreCleanupError(err);
  }

  let deletedCount = 0;
  for (const root of spillRoots) {
    for (const sub of spillDirNames) {
      const target = join(root, sub);
      try {
        lstatSync(target);
        rmSync(target, { recursive: true, force: true });
        deletedCount += 1;
      } catch {
        // Not present in this spill root.
      }
    }
  }
  return deletedCount;
}

function scrubTargetSidsFromJsonValue(val, targetSids, isScratchPathFn) {
  if (!val || typeof val !== 'object') return false;
  if (Array.isArray(val)) {
    let changed = false;
    for (let i = val.length - 1; i >= 0; i--) {
      const item = val[i];
      if (typeof item === 'string' && targetSids.has(item)) {
        val.splice(i, 1);
        changed = true;
      } else if (item && typeof item === 'object') {
        const itemSid = item.sessionId ?? item.id;
        const itemPath = item.path ?? item.cwd;
        if (
          (typeof itemSid === 'string' && targetSids.has(itemSid)) ||
          (typeof itemPath === 'string' && typeof isScratchPathFn === 'function' && isScratchPathFn(itemPath))
        ) {
          val.splice(i, 1);
          changed = true;
        } else if (scrubTargetSidsFromJsonValue(item, targetSids, isScratchPathFn)) {
          changed = true;
        }
      }
    }
    return changed;
  }
  let changed = false;
  for (const key of Object.keys(val)) {
    const matchesSidKey =
      targetSids.has(key) ||
      [...targetSids].some((sid) => key.startsWith(`${sid}:`) || key.startsWith(`${sid}/`));
    if (matchesSidKey) {
      delete val[key];
      changed = true;
      continue;
    }
    const child = val[key];
    if (child && typeof child === 'object' && !Array.isArray(child)) {
      const childPath = child.path ?? child.cwd;
      const childSid = child.sessionId;
      if (
        (typeof childSid === 'string' && targetSids.has(childSid)) ||
        (typeof childPath === 'string' && typeof isScratchPathFn === 'function' && isScratchPathFn(childPath))
      ) {
        delete val[key];
        changed = true;
        continue;
      }
    }
    if (child && typeof child === 'object') {
      if (scrubTargetSidsFromJsonValue(child, targetSids, isScratchPathFn)) {
        changed = true;
      }
    }
  }
  return changed;
}

function writeJsonAtomicSync(filePath, data) {
  try {
    writeFileAtomicSafeSync(filePath, `${JSON.stringify(data, null, 2)}\n`, { encoding: 'utf8' });
  } catch (err) {
    ignoreCleanupError(err);
  }
}

/**
 * Scrubs any references to `targetSids` (and ephemeral scratch workspace entries during cold
 * boot/exit sweeps) from flat JSON files in `<dshHome>/storages/`.
 */
export function scrubFlatStorageJsonFilesSync({
  dshHome,
  targetSids,
  scrubWorkspaceJson = false,
  isScratchPathFn = null,
} = {}) {
  if (!dshHome || !targetSids || targetSids.size === 0) return;
  const storagesDir = join(dshHome, 'storages');
  try {
    if (!lstatSync(storagesDir).isDirectory()) return;
  } catch {
    return;
  }

  const files = ['session_projcache.json', 'message_feedback.json'];
  if (scrubWorkspaceJson) files.push('workspace.json');

  for (const fileName of files) {
    const filePath = join(storagesDir, fileName);
    const rawBuf = readRegularFileBoundedSync(filePath, MAX_FLAT_STORAGE_JSON_BYTES, { rejectEmpty: true });
    if (!rawBuf) continue;
    const raw = rawBuf.toString('utf8');
    const checkScratch = fileName === 'workspace.json' ? isScratchPathFn : null;
    const mightContainSid = [...targetSids].some((sid) => sid && raw.includes(sid));
    const mightContainScratch = Boolean(checkScratch && raw.includes('ephem-'));
    if (!mightContainSid && !mightContainScratch) continue;

    let parsed = null;
    try {
      parsed = JSON.parse(raw);
    } catch {
      continue;
    }
    if (scrubTargetSidsFromJsonValue(parsed, targetSids, checkScratch)) {
      writeJsonAtomicSync(filePath, parsed);
    }
  }
}
