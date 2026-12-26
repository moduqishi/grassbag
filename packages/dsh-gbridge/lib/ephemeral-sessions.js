import { createHash, randomUUID } from 'node:crypto';
import {
  accessSync,
  chmodSync,
  constants as fsConstants,
  existsSync,
  lstatSync,
  mkdirSync,
  readdirSync,
  realpathSync,
  rmdirSync,
  rmSync,
  statSync,
  unlinkSync,
} from 'node:fs';
import { lstat, mkdir, open, readdir, rm, rmdir, stat } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { homedir, tmpdir } from 'node:os';
import { basename, dirname, isAbsolute, join, resolve, sep } from 'node:path';
import { ignoreCleanupError, logSuppressed } from './diagnostics.js';
import {
  OPEN_NOFOLLOW,
  OPEN_READ_NONBLOCK_FLAGS,
  readFdBounded,
  readRegularFileBoundedSync,
  writeFileAtomicSafe,
  writeFileAtomicSafeSync,
} from './safe-fs.js';
import {
  filterSurvivingSqliteAttachmentDigestsAsync,
  filterSurvivingSqliteAttachmentDigestsSync,
  harvestLiveSessionsInMemory,
  purgeSqlitePersistenceAsync,
  purgeSqlitePersistenceSync,
  purgeSqliteQueryIndexAsync,
  purgeSqliteQueryIndexSync,
  purgeToolSpillsSync,
  scrubFlatStorageJsonFilesSync,
  teardownLiveSessionsInMemoryAsync,
} from './ephemeral-sqlite-purge.js';
import {
  clearSessionProjectionCacheDirtyTimers,
  collectSessionRequestImageHashesToPurgeSync,
  purgeRequestImageHashesAsync,
  purgeRequestImageHashesSync,
  purgeSessionProjectionCacheAsync,
  purgeSessionProjectionCacheSync,
  scrubDeepSeekUploadIndexSync,
  snapshotRequestImageHashesSync,
  sweepOrphanedRequestImagesSync,
  sweepOrphanedSessionProjcacheSync,
} from './ephemeral-cache-cleanup.js';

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

function expandTargetSessionDirNames(targetSids) {
  const expanded = new Set();
  for (const sid of targetSids ?? []) {
    if (!sid) continue;
    const str = String(sid);
    expanded.add(str);
    expanded.add(encodeDshSessionDirSegment(str));
  }
  return expanded;
}

let zstdRepairModPromise = null;
let syncZstdDecodeFn = null;
let lazyZlibMod = null;

function ensureZstdRepairMod() {
  if (!zstdRepairModPromise) {
    zstdRepairModPromise = import('./session-image-repair.js')
      .then((mod) => {
        syncZstdDecodeFn = mod.decodeConcatenatedZstd;
        return mod;
      })
      .catch((err) => {
        zstdRepairModPromise = null;
        throw err;
      });
  }
  return zstdRepairModPromise;
}

function decodeZstdSyncOnDemand(buffer) {
  if (typeof syncZstdDecodeFn === 'function') {
    return syncZstdDecodeFn(buffer);
  }
  if (!lazyZlibMod) {
    const req = createRequire(import.meta.url);
    lazyZlibMod = req('node:zlib');
  }
  const decompressSync = lazyZlibMod.zstdDecompressSync;
  if (typeof decompressSync !== 'function') return '';
  // Multi-frame RFC 8878 scan matching `scanZstdFrames` without eager cold-boot import.
  const parts = [];
  let outBytes = 0;
  let offset = 0;
  while (offset + 4 <= buffer.length) {
    const magic = buffer.readUInt32LE(offset);
    if ((magic & 0xFFFFFFF0) === 0x184D2A50) {
      if (offset + 8 > buffer.length) break;
      const skip = buffer.readUInt32LE(offset + 4);
      if (offset + 8 + skip > buffer.length) break;
      offset += 8 + skip;
      continue;
    }
    if (magic !== 0xFD2FB528) break;
    const start = offset;
    offset += 4;
    if (offset >= buffer.length) break;
    const desc = buffer.readUInt8(offset++);
    if ((desc & 0x18) !== 0) break;
    const fcsFlag = desc >>> 6;
    const singleSeg = (desc & 0x20) !== 0;
    const hasCsum = (desc & 0x04) !== 0;
    const dictFlag = desc & 0x03;
    const dictBytes = dictFlag === 3 ? 4 : dictFlag;
    const fcsBytes = fcsFlag === 0 ? (singleSeg ? 1 : 0) : (1 << fcsFlag);
    const remHdr = (singleSeg ? 0 : 1) + dictBytes + fcsBytes;
    if (offset + remHdr > buffer.length) break;
    offset += remHdr;
    let torn = false;
    for (;;) {
      if (offset + 3 > buffer.length) { torn = true; break; }
      const bh = buffer.readUIntLE(offset, 3);
      offset += 3;
      const last = (bh & 1) !== 0;
      const bType = (bh >>> 1) & 0x03;
      const bSize = bh >>> 3;
      if (bType === 0x03) { torn = true; break; }
      const payload = bType === 0x01 ? 1 : bSize;
      if (offset + payload > buffer.length) { torn = true; break; }
      offset += payload;
      if (last) break;
    }
    if (torn) break;
    if (hasCsum) {
      if (offset + 4 > buffer.length) break;
      offset += 4;
    }
    const remainingBudget = MAX_TRANSCRIPT_READ_BYTES - outBytes;
    if (remainingBudget <= 0) break;
    const chunk = decompressSync(buffer.subarray(start, offset), { maxOutputLength: remainingBudget });
    outBytes += chunk.length;
    parts.push(chunk);
  }
  return parts.length > 0 ? Buffer.concat(parts).toString('utf8') : '';
}

// A closed app has no WebSocket owner, even when a provider is still
// streaming. Allow a short Cordis/UDS reconnect, not a 30-minute session.
const DEFAULT_ORPHAN_TTL_MS = 60 * 1000;
const MAX_PURGED_IDS = 512;
const MAX_DELETED_PERSISTENT_IDS = 4096;
const MAX_TRACKED_REQUEST_VARIANTS = 4096;
const REQUEST_IMAGE_WRAP_SYM = Symbol('grassbag.gbridge.requestImageObserved');
const MAX_OWNER_MARKER_BYTES = 1024 * 1024;
const MAX_DELETED_STATE_BYTES = 512 * 1024;
const MAX_TRANSCRIPT_READ_BYTES = 32 * 1024 * 1024;
const HEX_64_RE = /^[a-f0-9]{64}$/i;
const ATTACHMENT_ID_SCAN_RE = /"(?:attachmentId|sha256)"\s*:\s*"(?:sha256:)?([a-f0-9]{64})"/gi;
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

const REALPATH_CACHE = new Map();
const MAX_REALPATH_CACHE = 1024;
const REALPATH_CACHE_TTL_MS = 5000;
const EPHEM_FAST_RE = /\/\.?grassbag-ephemeral\/ephem-[0-9a-f-]{8,}(?:\/|$)/i;

function safeRealpathLocal(p) {
  if (typeof p !== 'string' || !p.trim()) return '';
  const abs = resolve(p.trim());
  const now = Date.now();
  const cached = REALPATH_CACHE.get(abs);
  if (cached && now - cached.ts <= REALPATH_CACHE_TTL_MS) {
    return cached.val;
  }
  try {
    const val = realpathSync(abs);
    if (REALPATH_CACHE.size >= MAX_REALPATH_CACHE) {
      const oldest = REALPATH_CACHE.keys().next().value;
      if (oldest !== undefined) REALPATH_CACHE.delete(oldest);
    }
    REALPATH_CACHE.set(abs, { val, ts: now });
    return val;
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

function buildDigestScanRegex(digestSet) {
  if (!digestSet || digestSet.size === 0) return null;
  const parts = [];
  for (const hex of digestSet) {
    if (HEX_64_RE.test(hex)) parts.push(hex);
  }
  return parts.length > 0 ? new RegExp(parts.join('|'), 'gi') : null;
}

function deleteMatchedDigestsFromText(text, remaining) {
  if (!text || remaining.size === 0) return;
  const re = buildDigestScanRegex(remaining);
  if (!re) return;
  let m;
  while ((m = re.exec(text)) !== null) {
    remaining.delete(m[0].toLowerCase());
    if (remaining.size === 0) break;
  }
}

function resolveCanonicalPath(p) {
  if (typeof p !== 'string' || !p.trim()) return '';
  let cur = resolve(p.trim());
  const tail = [];
  for (;;) {
    try {
      const real = realpathSync(cur);
      return tail.length > 0 ? join(real, ...tail.reverse()) : real;
    } catch {
      const parent = dirname(cur);
      if (parent === cur) return resolve(p.trim());
      tail.push(basename(cur));
      cur = parent;
    }
  }
}

function canonicalizeAncestorPath(p) {
  if (typeof p !== 'string' || !p.trim()) return '';
  const abs = resolve(p.trim());
  try {
    if (lstatSync(abs).isSymbolicLink()) {
      const parent = dirname(abs);
      return parent === abs ? abs : join(resolveCanonicalPath(parent), basename(abs));
    }
  } catch {
    // Path does not exist yet; canonicalize existing ancestors below.
  }
  return resolveCanonicalPath(abs);
}

function matchesDshHome(markerHome, expectedHome, expectedRealHome = '') {
  if (typeof markerHome !== 'string' || !markerHome) return false;
  if (markerHome === expectedHome) return true;
  const targetRealHome = expectedRealHome || canonicalizeAncestorPath(expectedHome);
  if (!targetRealHome) return false;
  try {
    const markerStat = lstatSync(markerHome);
    if (!markerStat.isDirectory()) return false;
    const markerReal = realpathSync(markerHome);
    if (existsSync(expectedHome)) {
      const expectedStat = lstatSync(expectedHome);
      if (!expectedStat.isDirectory()) return false;
      return markerReal === realpathSync(expectedHome);
    }
    return markerReal === targetRealHome;
  } catch {
    return false;
  }
}

// Cleanup must never rely on the display-path cache. A directory with the
// same name can belong to someone else by the time a delayed close runs.
function directoryIdentity(path) {
  const info = lstatSync(path, { bigint: true });
  if (!info.isDirectory() || realpathSync(path) !== path) throw new Error('unverified directory');
  return [info.dev, info.ino, info.birthtimeNs].join(':');
}

function scratchIdentity(workDir) {
  return directoryIdentity(dirname(workDir)) + '/' + directoryIdentity(workDir);
}

function safeStoragePath(home, ...parts) {
  try {
    let path = home;
    for (const part of ['', ...parts]) {
      path = join(path, part);
      const entry = lstatSync(path, { throwIfNoEntry: false });
      if (!entry) return true;
      if (!entry.isDirectory()) return false; // includes all symbolic links
    }
    return true;
  } catch {
    return false;
  }
}

function verifiedAttachmentBuckets(home, digests) {
  const parent = join(home, 'attachments', 'v1');
  const prefixes = new Set([...digests].map(hex => hex.slice(0,2)));
  for (const prefix of prefixes) {
    for (const bucket of ['objects', 'file-objects', 'blobs', 'files']) {
      if (!safeStoragePath(parent, bucket, prefix)) return false;
    }
  }
  return true;
}

function safeStorageRoots(home) {
  return safeStoragePath(home, 'sessions') &&
    safeStoragePath(home, 'sessions', '.segments') &&
    safeStoragePath(home, 'storages', 'session_projcache', 'sessions') &&
    safeStoragePath(home, 'storages', 'message_feedback') &&
    safeStoragePath(home, 'attachments', 'v1');
}

// Detect accidental edits/truncation, not a grant. The allowed roots come
// exclusively from the running bridge; a marker cannot select a deletion root.
function markerChecksum(meta) {
  const { checksum, ...contents } = meta;
  return createHash('sha256').update(JSON.stringify(contents)).digest('hex');
}

function readOwnerMarker(path, home, roots, live = null, realHome = '') {
  try {
    if (!safeStorageRoots(home)) return null;
    directoryIdentity(dirname(path));
    const rawBuf = readRegularFileBoundedSync(path, MAX_OWNER_MARKER_BYTES, { rejectEmpty: true });
    if (!rawBuf) return null;
    const meta = JSON.parse(rawBuf.toString('utf8'));
    if (!meta || ![1, 2].includes(meta.v) || !Number.isInteger(meta.pid) || meta.pid <= 0 ||
        typeof meta.bootId !== 'string' || !meta.bootId || !Number.isFinite(meta.createdAtMs) ||
        typeof meta.token !== 'string' || !/^ephem-[A-Za-z0-9_-]+$/.test(meta.token) ||
        basename(path) !== meta.token + '.json' ||
        typeof meta.workDir !== 'string' || !meta.workDir ||
        (meta.sessionId !== null && !isSafeSessionIdSegment(meta.sessionId)) ||
        ![meta.childSessionIds ?? [], meta.createdDigests ?? [], meta.borrowedDigests ?? []].every(Array.isArray) ||
        !(meta.childSessionIds ?? []).every(isSafeSessionIdSegment) ||
        ![...(meta.createdDigests ?? []), ...(meta.borrowedDigests ?? [])].every(hex =>
          typeof hex === 'string' && HEX_64_RE.test(hex))) return null;
    if (!verifiedAttachmentBuckets(home, meta.createdDigests ?? [])) return null;

    if (meta.v === 2) {
      if (!matchesDshHome(meta.dshHome, home, realHome) ||
          !roots.some(root => join(root, meta.token) === meta.workDir)) return null;
      const identity = scratchIdentity(meta.workDir);
      if (meta.identity !== identity || markerChecksum(meta) !== meta.checksum) return null;
      if (live && (live.identity !== identity || live.workDir !== meta.workDir ||
          live.token !== meta.token || live.sessionId !== meta.sessionId ||
          live.createdAtMs !== meta.createdAtMs || meta.pid !== process.pid ||
          live.bootId !== meta.bootId)) return null;
      return meta;
    }

    // Legacy v1 markers did not record inode identity and may store a logical
    // path under an OS-managed ancestor symlink (e.g. macOS /var -> /private/var).
    // Strictly verify neither workDir nor its direct parent scratch root is a
    // symlink before canonicalizing and comparing against allowed roots & realDshHome.
    if (live || !meta.sessionId) return null;
    if (!matchesDshHome(meta.dshHome, home, realHome)) return null;
    if (resolve(meta.workDir) !== meta.workDir || basename(meta.workDir) !== meta.token) return null;
    const workParent = dirname(meta.workDir);
    if (!lstatSync(workParent).isDirectory() || !lstatSync(meta.workDir).isDirectory()) return null;
    const realWorkDir = realpathSync(meta.workDir);
    const realWorkParent = realpathSync(workParent);
    if (dirname(realWorkDir) !== realWorkParent || basename(realWorkDir) !== meta.token) return null;
    const canonicalRoots = roots
      .map((root) => {
        try {
          return lstatSync(root).isDirectory() ? realpathSync(root) : null;
        } catch {
          return null;
        }
      })
      .filter(Boolean);
    if (!canonicalRoots.some(realRoot => join(realRoot, meta.token) === realWorkDir)) return null;
    scratchIdentity(realWorkDir);
    const sessions = join(home, 'sessions');
    const matching = readdirSync(sessions, { withFileTypes: true }).some(entry =>
      entry.isDirectory() && (entry.name.endsWith('-' + meta.token) ||
        entry.name.endsWith('-' + meta.token + '--')) &&
      lstatSync(join(sessions, entry.name, meta.sessionId), { throwIfNoEntry: false })?.isDirectory());
    if (!matching) return null;
    return { ...meta, workDir: realWorkDir };
  } catch {
    return null;
  }
}

function verifiedOwner(record, home, roots, dirs, realHome = '') {
  if (!record?.token || !record.identity) return false;
  const paths = dirs.map(dir => join(dir, record.token + '.json')).filter(existsSync);
  return paths.length === 1 && Boolean(readOwnerMarker(paths[0], home, roots, record, realHome));
}

function isContainedScratchDirInRoots(dirPath, roots) {
  if (typeof dirPath !== 'string' || !dirPath.trim() || !Array.isArray(roots) || roots.length === 0) {
    return false;
  }
  const realTarget = safeRealpathLocal(dirPath);
  if (!realTarget || !basename(realTarget).startsWith('ephem-')) return false;
  const parent = dirname(realTarget);
  return roots.some((root) => Boolean(root) && parent === root);
}

function removeRegistryMarkerInDirsSync(token, registryDirs) {
  if (!token || !Array.isArray(registryDirs)) return;
  for (const regDir of registryDirs) {
    if (!regDir) continue;
    try {
      unlinkSync(join(regDir, `${token}.json`));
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

function filterUnreferencedAttachmentDigestsStaticSync(candidateDigests, excludedSidsSet, home, activeRecords = []) {
  const remaining = new Set();
  for (const rawHex of candidateDigests ?? []) {
    const hex = String(rawHex || '').toLowerCase();
    if (HEX_64_RE.test(hex)) remaining.add(hex);
  }
  for (const rec of activeRecords) {
    if (!rec || excludedSidsSet.has(rec.sessionId)) continue;
    for (const activeHex of [...(rec.createdDigests ?? []), ...(rec.borrowedDigests ?? [])]) {
      remaining.delete(String(activeHex).toLowerCase());
    }
  }
  if (remaining.size === 0 || !home) return remaining;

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
          const raw = readRegularFileBoundedSync(full, MAX_TRANSCRIPT_READ_BYTES, { rejectEmpty: true });
          if (!raw) continue;
          const text = ent.name.endsWith('.zstd') ? decodeZstdSyncOnDemand(raw) : raw.toString('utf8');
          deleteMatchedDigestsFromText(text, remaining);
        } catch (err) {
          ignoreCleanupError(err);
        }
      }
    }
  };
  if (existsSync(sessionsRoot)) {
    walkSync(sessionsRoot, 0);
  }
  filterSurvivingSqliteAttachmentDigestsSync({
    dshHome: home,
    remaining,
    excludedSids: excludedSidsSet,
  });
  return remaining;
}

function harvestDigestsFromPathSync(targetPath, digestsOut, depth = 0) {
  if (!targetPath || !digestsOut || depth > 4) return;
  let lst;
  try {
    lst = lstatSync(targetPath);
  } catch {
    return;
  }
  if (lst.isSymbolicLink()) return;
  if (lst.isFile()) {
    const name = basename(targetPath);
    if (!name.includes('.jsonl')) return;
    try {
      const raw = readRegularFileBoundedSync(targetPath, MAX_TRANSCRIPT_READ_BYTES, { rejectEmpty: true });
      if (!raw) return;
      const text = name.endsWith('.zstd') ? decodeZstdSyncOnDemand(raw) : raw.toString('utf8');
      if (!text) return;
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
    } catch (err) {
      ignoreCleanupError(err);
    }
    return;
  }
  if (!lst.isDirectory()) return;
  let entries;
  try {
    entries = readdirSync(targetPath, { withFileTypes: true });
  } catch {
    return;
  }
  for (const ent of entries) {
    if (ent.isSymbolicLink()) continue;
    const full = join(targetPath, ent.name);
    if (ent.isDirectory() || (ent.isFile() && ent.name.includes('.jsonl'))) {
      harvestDigestsFromPathSync(full, digestsOut, depth + 1);
    }
  }
}

function shredEntryStaticSync({
  dshHome,
  sessionIds = [],
  workDir = '',
  token = '',
  createdAtMs = 0,
  createdDigests = [],
  borrowedDigests = [],
  baselineRequestImages = null,
  runtimeVariantToAttachment = null,
  runtimeAttachmentToVariants = null,
  scratchRoots = [],
  activeRecords = [],
}) {
  if (!dshHome) return;
  const sessionsRoot = join(dshHome, 'sessions');
  const targetSidSet = new Set(sessionIds.filter(Boolean).map(String));
  const allCandidateDigests = new Set();
  for (const rawHex of createdDigests ?? []) {
    const hex = String(rawHex || '').toLowerCase();
    if (HEX_64_RE.test(hex)) allCandidateDigests.add(hex);
  }
  const sqlitePurged = purgeSqlitePersistenceSync({
    dshHome,
    targetSids: targetSidSet,
    discoveredWorkDir: workDir,
  });
  for (const hex of sqlitePurged.harvestedDigests) {
    allCandidateDigests.add(hex);
  }
  purgeSqliteQueryIndexSync({ dshHome, targetSids: targetSidSet });
  purgeToolSpillsSync({ targetSids: targetSidSet });
  scrubFlatStorageJsonFilesSync({
    dshHome,
    targetSids: targetSidSet,
    scrubWorkspaceJson: true,
    isScratchPathFn: (p) => Boolean(workDir && (p === workDir || p.startsWith(workDir + sep))),
  });
  const otherLiveSids = new Set();
  for (const rec of activeRecords ?? []) {
    if (!rec || targetSidSet.has(rec.sessionId)) continue;
    otherLiveSids.add(rec.sessionId);
    for (const cid of rec.childSessionIds ?? []) otherLiveSids.add(cid);
  }
  purgeSessionProjectionCacheSync({
    dshHome,
    targetSids: targetSidSet,
    workDir,
    otherLiveSids,
  });
  const targetDirNames = expandTargetSessionDirNames(targetSidSet);
  try {
    if (existsSync(sessionsRoot)) {
      for (const ent of readdirSync(sessionsRoot, { withFileTypes: true })) {
        if (ent.name === '.segments') continue;
        const full = join(sessionsRoot, ent.name);
        if (ent.isFile()) {
          const stem = ent.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
          if (targetDirNames.has(ent.name) || targetDirNames.has(stem)) {
            harvestDigestsFromPathSync(full, allCandidateDigests);
            try { rmSync(full, { force: true }); } catch (err) { ignoreCleanupError(err); }
          }
          continue;
        }
        if (!ent.isDirectory()) continue;
        const slugDir = full;
        if (targetDirNames.has(ent.name)) {
          harvestDigestsFromPathSync(slugDir, allCandidateDigests);
          try { rmSync(slugDir, { recursive: true, force: true }); } catch (err) { ignoreCleanupError(err); }
          continue;
        }
        let innerEntries = [];
        try {
          innerEntries = readdirSync(slugDir, { withFileTypes: true });
        } catch {
          innerEntries = [];
        }
        for (const inner of innerEntries) {
          const stem = inner.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
          if (!targetDirNames.has(inner.name) && !targetDirNames.has(stem)) continue;
          const candidate = join(slugDir, inner.name);
          harvestDigestsFromPathSync(candidate, allCandidateDigests);
          try { rmSync(candidate, { recursive: true, force: true }); } catch (err) { ignoreCleanupError(err); }
        }
        try { rmdirSync(slugDir); } catch (err) { ignoreCleanupError(err); }
      }
    }
  } catch (err) {
    ignoreCleanupError(err);
  }

  // A digest already present before the upload is not owned by this
  // scratch session, even if DSH refreshed its mtime or echoed its ID.
  const protectedAttachmentDigests = new Set();
  for (const hex of borrowedDigests) {
    const norm = String(hex || '').toLowerCase();
    if (HEX_64_RE.test(norm)) protectedAttachmentDigests.add(norm);
    allCandidateDigests.delete(norm);
  }
  for (const rec of activeRecords ?? []) {
    if (!rec || targetSidSet.has(rec.sessionId)) continue;
    for (const activeHex of [...(rec.createdDigests ?? []), ...(rec.borrowedDigests ?? [])]) {
      const norm = String(activeHex || '').toLowerCase();
      if (HEX_64_RE.test(norm)) protectedAttachmentDigests.add(norm);
    }
  }
  const exclusiveDigests = filterUnreferencedAttachmentDigestsStaticSync(
    allCandidateDigests,
    targetSidSet,
    dshHome,
    activeRecords,
  );
  for (const hex of allCandidateDigests) {
    if (!exclusiveDigests.has(hex)) protectedAttachmentDigests.add(hex);
  }
  const attRoot = join(dshHome, 'attachments', 'v1');
  for (const hex of exclusiveDigests) {
    const prefix = hex.slice(0, 2);
    for (const sub of ['objects', 'file-objects', 'blobs']) {
      try { rmSync(join(attRoot, sub, prefix, hex), { force: true }); } catch (err) { ignoreCleanupError(err); }
      try { rmdirSync(join(attRoot, sub, prefix)); } catch (err) { ignoreCleanupError(err); }
    }
    try { rmSync(join(attRoot, 'files', prefix, hex), { recursive: true, force: true }); } catch (err) { ignoreCleanupError(err); }
    try { rmdirSync(join(attRoot, 'files', prefix)); } catch (err) { ignoreCleanupError(err); }
  }

  const reqImgVariants = collectSessionRequestImageHashesToPurgeSync({
    dshHome,
    exclusiveDigests,
    protectedAttachmentDigests,
    baselineHashes: baselineRequestImages,
    createdAtMs,
    runtimeVariantToAttachment,
    runtimeAttachmentToVariants,
    includeSessionLifetimeDiff: true,
  });
  if (reqImgVariants.size > 0) {
    purgeRequestImageHashesSync({ dshHome, variantHashes: reqImgVariants });
  }
  if (exclusiveDigests.size > 0 || reqImgVariants.size > 0) {
    scrubDeepSeekUploadIndexSync(dshHome, {
      removeAttachmentDigests: exclusiveDigests,
      removeVariantDigests: reqImgVariants,
    });
  }

  if (workDir && isContainedScratchDirInRoots(workDir, scratchRoots)) {
    try { rmSync(workDir, { recursive: true, force: true }); } catch (err) { ignoreCleanupError(err); }
  }
}

function shredStashedSession(item, survivors) {
  if (item.timer) clearTimeout(item.timer);
  if (!verifiedOwner(item, item.dshHome, item.scratchRoots, item.registryDirs)) return;
  shredEntryStaticSync({
    dshHome: item.dshHome,
    sessionIds: [item.sessionId, ...(item.childSessionIds ?? [])],
    workDir: item.workDir,
    token: item.token,
    createdAtMs: item.createdAtMs ?? 0,
    createdDigests: item.createdDigests ?? [],
    borrowedDigests: item.borrowedDigests ?? [],
    baselineRequestImages: item.baselineRequestImages ? new Set(item.baselineRequestImages) : null,
    scratchRoots: item.scratchRoots ?? [],
    activeRecords: survivors,
  });
  removeRegistryMarkerInDirsSync(item.token, item.registryDirs ?? []);
}

function shredHotReloadStashOnProcessExit() {
  const map = globalThis[HOT_RELOAD_STASH_KEY];
  if (!(map instanceof Map)) return;
  for (const items of map.values()) {
    if (!Array.isArray(items)) continue;
    for (const item of items) shredStashedSession(item, []);
  }
  map.clear();
}

function writerMayBeAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  if (pid === process.pid) return true;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err?.code !== 'ESRCH';
  }
}

export function isEphemeralScratchPath(rawPath, canonicalRoot = '') {
  if (typeof rawPath !== 'string') return false;
  const trimmed = rawPath.trim();
  if (!trimmed) return false;
  const normalized = trimmed.replace(/\\/g, '/');
  if (EPHEM_FAST_RE.test(normalized)) {
    return true;
  }
  if (!canonicalRoot) return false;
  const abs = resolve(trimmed);
  if (abs === canonicalRoot || abs.startsWith(`${canonicalRoot}${sep}`)) {
    return true;
  }
  const resolved = safeRealpathLocal(abs);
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
    this.realDshHome = canonicalizeAncestorPath(this.dshHome) || this.dshHome;
    this._explicitRootProvided = Boolean(ephemeralRootDir || process.env.GBRIDGE_EPHEMERAL_ROOT);
    const primaryRawRoot = ephemeralRootDir || process.env.GBRIDGE_EPHEMERAL_ROOT || join(tmpdir(), 'grassbag-ephemeral');
    this.fallbackEphemeralRootDir = resolve(join(this.dshHome, '.grassbag-ephemeral'));
    const chosenRoot = this._ensureWritableScratchRootSync(primaryRawRoot);
    this.ephemeralRootDir = chosenRoot.ephemeralRootDir;
    this.realEphemeralRootDir = chosenRoot.realEphemeralRootDir;
    this.registryDir = join(this.realEphemeralRootDir || this.ephemeralRootDir, '.registry');
    this.realFallbackRootDir = canonicalizeAncestorPath(this.fallbackEphemeralRootDir) || join(this.realDshHome, '.grassbag-ephemeral');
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
    this._guardDisposers = [];
    this._disposed = false;
    this._periodicSweepTimer = null;
    this._variantToAttachment = new Map();
    this._attachmentToVariants = new Map();
    this._lateProjcacheEvictInFlight = new Set();
    this.lastCacheSweepStats = null;

    this._deletedStateFile = join(this.fallbackEphemeralRootDir, 'deleted-sessions.json');
    this._loadPersistedDeletedStateSync();
    this._adoptHotReloadStashedRecordsSync();

    this._exitHandler = () => {
      this._shredAllActiveSync();
    };
    process.once('exit', this._exitHandler);
    this._startPeriodicSweepTimer();
  }

  _startPeriodicSweepTimer() {
    if (this._periodicSweepTimer) {
      clearInterval(this._periodicSweepTimer);
      this._periodicSweepTimer = null;
    }
    if (this._disposed) return;
    const intervalMs = this.orphanTtlMs > 0
      ? Math.max(15_000, Math.min(60_000, this.orphanTtlMs))
      : 60_000;
    this._periodicSweepTimer = setInterval(() => {
      if (this._disposed) return;
      try {
        this.sweepOrphanedOnBoot({ periodic: true });
      } catch (err) {
        ignoreCleanupError(err);
      }
    }, intervalMs);
    this._periodicSweepTimer.unref?.();
  }

  _recordRequestImageVariant(rawAttachmentId, rawVariantId) {
    const attHex = String(rawAttachmentId ?? '').trim().replace(/^sha256:/i, '').toLowerCase();
    const varHex = String(rawVariantId ?? '').trim().replace(/^sha256:/i, '').toLowerCase();
    if (!HEX_64_RE.test(attHex) || !HEX_64_RE.test(varHex)) return;
    if (this._variantToAttachment.has(varHex)) this._variantToAttachment.delete(varHex);
    this._variantToAttachment.set(varHex, attHex);
    let set = this._attachmentToVariants.get(attHex);
    if (!set) {
      set = new Set();
      this._attachmentToVariants.set(attHex, set);
    }
    set.add(varHex);
    while (this._variantToAttachment.size > MAX_TRACKED_REQUEST_VARIANTS) {
      const oldest = this._variantToAttachment.entries().next().value;
      if (!oldest) break;
      const [oldVar, oldAtt] = oldest;
      this._variantToAttachment.delete(oldVar);
      const oldSet = this._attachmentToVariants.get(oldAtt);
      if (oldSet) {
        oldSet.delete(oldVar);
        if (oldSet.size === 0) this._attachmentToVariants.delete(oldAtt);
      }
    }
  }

  _forgetTrackedRequestVariants(variantHashes, attachmentHashes) {
    for (const rawVar of variantHashes ?? []) {
      const vHex = String(rawVar ?? '').toLowerCase();
      const att = this._variantToAttachment.get(vHex);
      this._variantToAttachment.delete(vHex);
      if (att) {
        const set = this._attachmentToVariants.get(att);
        if (set) {
          set.delete(vHex);
          if (set.size === 0) this._attachmentToVariants.delete(att);
        }
      }
    }
    for (const rawAtt of attachmentHashes ?? []) {
      const aHex = String(rawAtt ?? '').toLowerCase();
      const set = this._attachmentToVariants.get(aHex);
      if (!set) continue;
      for (const vHex of set) this._variantToAttachment.delete(vHex);
      this._attachmentToVariants.delete(aHex);
    }
  }

  _observeAttachmentsService(attSvc) {
    if (!attSvc || typeof attSvc.readImageRequest !== 'function') return null;
    if (attSvc[REQUEST_IMAGE_WRAP_SYM]) return null;
    const orig = attSvc.readImageRequest;
    const manager = this;
    const wrapped = function observedReadImageRequest(ref, ...rest) {
      const res = orig.call(this, ref, ...rest);
      const recordFromResult = (val) => {
        if (!val || typeof val !== 'object') return;
        const attId = val.attachment?.attachmentId ?? ref?.attachmentId;
        const varId = val.variantId;
        if (attId && varId) manager._recordRequestImageVariant(attId, varId);
      };
      if (res && typeof res.then === 'function') {
        return res.then((val) => {
          try { recordFromResult(val); } catch (err) { ignoreCleanupError(err); }
          return val;
        });
      }
      try { recordFromResult(res); } catch (err) { ignoreCleanupError(err); }
      return res;
    };
    try {
      attSvc.readImageRequest = wrapped;
      attSvc[REQUEST_IMAGE_WRAP_SYM] = true;
      return () => {
        try {
          if (attSvc.readImageRequest === wrapped) {
            attSvc.readImageRequest = orig;
          }
          delete attSvc[REQUEST_IMAGE_WRAP_SYM];
        } catch (err) {
          ignoreCleanupError(err);
        }
      };
    } catch {
      return null;
    }
  }

  _scheduleLateProjcacheEviction(sid, ctx) {
    if (this._disposed || !isSafeSessionIdSegment(sid)) return;
    if (this.records.has(sid)) return;
    try {
      if (ctx?.get?.('sessions')?.get?.(sid)) return;
    } catch {
      // Ignore strict proxy errors.
    }
    if (this._lateProjcacheEvictInFlight.has(sid)) return;
    this._lateProjcacheEvictInFlight.add(sid);
    setImmediate(() => {
      if (this._disposed || this.records.has(sid)) {
        this._lateProjcacheEvictInFlight.delete(sid);
        return;
      }
      purgeSessionProjectionCacheAsync({
        dshHome: this.dshHome,
        ctx: ctx ?? this._runtimeDeps?.ctx,
        targetSids: new Set([sid]),
      })
        .catch(ignoreCleanupError)
        .finally(() => {
          this._lateProjcacheEvictInFlight.delete(sid);
        });
    });
  }

  attachRuntimeDeps(deps) {
    this._runtimeDeps = deps ?? null;
    this._reconcileDeferredUnarchivesAsync();
  }

  _clearGuardDisposers() {
    while (this._guardDisposers.length > 0) {
      const fn = this._guardDisposers.pop();
      if (typeof fn === 'function') {
        try {
          fn();
        } catch (err) {
          ignoreCleanupError(err);
        }
      }
    }
  }

  /**
   * Registers:
   * 1. A global, prepended Cordis `working-directory/access` waterfall guard so that if an
   *    active ephemeral session's `/tmp/grassbag-ephemeral/ephem-*` scratch directory is
   *    deleted mid-turn (e.g. AI runs `rm -rf <cwd>` when asked to delete files it created,
   *    or OS `/tmp` cleanup wipes it), it is recreated synchronously (`0o700`) right before
   *    DSH's `WorkingDirectoryService.ensure()` runs `ctx.fs.stat(target)` — eliminating
   *    `WORKING_DIRECTORY_UNAVAILABLE` errors while never resurrecting explicitly purged sessions.
   * 2. A zero-overhead `systemPrompt.context` rule active ONLY for Temporary Chat sessions
   *    instructing the AI to delete files *inside* the sandbox root rather than removing the
   *    sandbox root directory itself.
   */
  attachWorkingDirectoryGuard(ctx) {
    if (this._disposed || !ctx) return null;
    this._clearGuardDisposers();

    let injectedWorkingDir = null;
    const readSessionId = (agent) =>
      String(agent?.session?.id ?? agent?.session?.header?.id ?? agent?.id ?? '');
    const readCurrentCwd = (agent) => {
      try {
        const wdSvc = injectedWorkingDir ?? (typeof ctx.get === 'function' ? ctx.get('workingDirectory') : null);
        if (wdSvc && typeof wdSvc.get === 'function' && agent?.session) {
          return String(wdSvc.get(agent.session) ?? '');
        }
      } catch {
        // Strict Cordis Context Proxy without inject: fall back safely to header.cwd / path.
      }
      return '';
    };

    if (typeof ctx.on === 'function') {
      const disposeWd = ctx.on(
        'working-directory/access',
        ({ agent, path } = {}, next) => {
          if (!this._disposed) {
            try {
              const sid = readSessionId(agent);
              const headerCwd = String(agent?.session?.header?.cwd ?? '');
              const currentCwd = readCurrentCwd(agent);
              const pathHint = typeof path === 'string' ? path : '';
              const cwdHint = headerCwd || currentCwd || pathHint;
              if (sid || cwdHint) {
                this.ensureWorkDir(sid, { cwdHint, adoptLiveIfContained: true });
              }
            } catch (err) {
              logSuppressed(this.logger, 'ephemeral', err, { level: 'debug', detail: 'working-directory/access guard error' });
            }
          }
          return typeof next === 'function' ? next() : undefined;
        },
        { prepend: true, global: true },
      );
      if (typeof disposeWd === 'function') {
        this._guardDisposers.push(disposeWd);
      }

      // Post-purge race guard: DSH's `SessionProjectionCache` triggers an async
      // `flushSoft(session, 'detach')` on `session/disposed`. If any delayed write
      // lands in `session_projcache` for an already-purged ephemeral or deleted
      // persistent session, evict it immediately from memory and disk.
      const disposeDomainChanged = ctx.on(
        'domain/changed',
        (event) => {
          if (this._disposed || !event || typeof event !== 'object') return;
          if (event.domain !== 'session_projcache' || event.table !== 'sessions' || event.operation !== 'put') {
            return;
          }
          const sid = String(event.key ?? '');
          if (sid && this.isClosedOrDeletedSession(sid) && !this.records.has(sid)) {
            this._scheduleLateProjcacheEviction(sid, ctx);
          }
        },
        { global: true },
      );
      if (typeof disposeDomainChanged === 'function') {
        this._guardDisposers.push(disposeDomainChanged);
      }

      const disposeSessionDisposed = ctx.on(
        'session/disposed',
        (session) => {
          if (this._disposed || !session) return;
          const sid = String(session?.id ?? session?.header?.id ?? '');
          if (sid && this.isClosedOrDeletedSession(sid) && !this.records.has(sid)) {
            this._scheduleLateProjcacheEviction(sid, ctx);
          }
        },
        { global: true },
      );
      if (typeof disposeSessionDisposed === 'function') {
        this._guardDisposers.push(disposeSessionDisposed);
      }
    }

    if (typeof ctx.get === 'function') {
      try {
        const directAtt = ctx.get('attachments');
        const disposeDirectAtt = this._observeAttachmentsService(directAtt);
        if (typeof disposeDirectAtt === 'function') {
          this._guardDisposers.push(disposeDirectAtt);
        }
      } catch {
        // Strict Cordis Context Proxy without inject: handled by ctx.inject(['attachments']) below.
      }
    }

    if (typeof ctx.inject === 'function') {
      try {
        const offAttInject = ctx.inject(['attachments'], (attCtx) => {
          if (this._disposed) return;
          const svc = attCtx?.attachments ?? attCtx?.get?.('attachments') ?? null;
          const restore = this._observeAttachmentsService(svc);
          if (typeof restore === 'function') {
            if (typeof attCtx?.effect === 'function') {
              attCtx.effect(() => restore, 'gbridge: ephemeral attachments variant observer');
            } else {
              this._guardDisposers.push(restore);
            }
          }
        });
        if (typeof offAttInject === 'function') {
          this._guardDisposers.push(offAttInject);
        }
      } catch (err) {
        logSuppressed(this.logger, 'ephemeral', err, { level: 'debug', detail: 'ctx.inject(attachments) skipped' });
      }
      try {
        const offWdInject = ctx.inject(['workingDirectory'], (wdCtx) => {
          if (this._disposed) return;
          const svc = wdCtx?.workingDirectory ?? wdCtx?.get?.('workingDirectory') ?? null;
          injectedWorkingDir = svc;
          if (typeof wdCtx?.effect === 'function') {
            wdCtx.effect(() => () => {
              if (injectedWorkingDir === svc) injectedWorkingDir = null;
            }, 'gbridge: ephemeral workingDirectory ref');
          }
        });
        if (typeof offWdInject === 'function') {
          this._guardDisposers.push(offWdInject);
        }
      } catch (err) {
        logSuppressed(this.logger, 'ephemeral', err, { level: 'debug', detail: 'ctx.inject(workingDirectory) skipped' });
      }

      try {
        const offSpInject = ctx.inject(['systemPrompt'], (spCtx) => {
          if (this._disposed) return;
          const sp = spCtx?.systemPrompt ?? spCtx?.get?.('systemPrompt');
          if (!sp || typeof sp.context !== 'function') return;
          const registerContext = () => {
            try {
              const order = typeof sp.getContextOrder === 'function'
                ? (sp.getContextOrder('WORKING_DIRECTORY') ?? 50) + 1
                : 51;
              const offCtx = sp.context({
                name: 'grassbag:ephemeral-sandbox-guard',
                order,
                interpolate: false,
                text: (context) => {
                  if (this._disposed || !context?.agent) return '';
                  const sid = readSessionId(context.agent);
                  const cwd = String(context.agent?.session?.header?.cwd ?? '') || readCurrentCwd(context.agent);
                  const rec = this._findRecordForSessionOrCwd(sid, cwd);
                  if (!rec || !rec.workDir) return '';
                  this.ensureWorkDir(rec.sessionId);
                  return (
                    `[Temporary Chat Sandbox] The working directory ${JSON.stringify(rec.workDir)} is the required session sandbox root. ` +
                    `When asked to delete files you created, delete only files or subdirectories INSIDE ${JSON.stringify(rec.workDir)} ` +
                    `(for example \`rm -f <file>\` or \`find ${JSON.stringify(rec.workDir)} -mindepth 1 -delete\`), ` +
                    `and NEVER remove the sandbox root directory itself (never run \`rm -rf ${JSON.stringify(rec.workDir)}\`, \`rm -rf .\`, or \`rmdir ${JSON.stringify(rec.workDir)}\`).`
                  );
                },
              });
              return typeof offCtx === 'function' ? offCtx : () => {};
            } catch (err) {
              logSuppressed(this.logger, 'ephemeral', err, { level: 'debug', detail: 'ephemeral systemPrompt.context registration skipped' });
              return () => {};
            }
          };
          if (typeof spCtx?.effect === 'function') {
            spCtx.effect(registerContext, 'gbridge: ephemeral sandbox prompt guard');
          } else {
            const offCtx = registerContext();
            if (typeof offCtx === 'function') this._guardDisposers.push(offCtx);
          }
        });
        if (typeof offSpInject === 'function') {
          this._guardDisposers.push(offSpInject);
        }
      } catch (err) {
        logSuppressed(this.logger, 'ephemeral', err, { level: 'debug', detail: 'ctx.inject(systemPrompt) skipped' });
      }
    }

    return () => this._clearGuardDisposers();
  }

  _loadPersistedDeletedStateSync() {
    try {
      const rawBuf = readRegularFileBoundedSync(this._deletedStateFile, MAX_DELETED_STATE_BYTES, { rejectEmpty: true });
      if (!rawBuf) return;
      const raw = JSON.parse(rawBuf.toString('utf8'));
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
      const payload = JSON.stringify({
        v: 1,
        deletedIds: Array.from(this.deletedPersistentSessionIds),
        deferredUnarchiveIds: Array.from(this.pendingDeferredUnarchiveIds),
      });
      writeFileAtomicSafeSync(this._deletedStateFile, payload);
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
      if (!item?.sessionId || !item?.workDir) continue;
      if (item.timer) clearTimeout(item.timer);
      if (item.expiresAt != null && item.expiresAt <= Date.now()) {
        shredStashedSession(item, stashed.filter((other) => other !== item && other.expiresAt > Date.now()));
        continue;
      }
      if (!verifiedOwner(item, this.dshHome, item.scratchRoots, item.registryDirs, this.realDshHome)) continue;
      const rec = {
        sessionId: String(item.sessionId),
        workDir: item.workDir,
        token: item.token || basename(item.workDir),
        identity: item.identity,
        createdAtMs: item.createdAtMs || Date.now(),
        // The reload handoff is in-process only. Never include grants,
        // receipts or payloads in a crash marker or the profile database.
        lease: item.lease ?? randomUUID(),
        deliveries: item.deliveries ?? new Map(),
        expiresAt: item.expiresAt,
        createdDigests: new Set(item.createdDigests ?? []),
        borrowedDigests: new Set(item.borrowedDigests ?? []),
        baselineRequestImages: item.baselineRequestImages
          ? new Set(item.baselineRequestImages)
          : snapshotRequestImageHashesSync(this.dshHome),
        childSessionIds: new Set(item.childSessionIds ?? []),
        subscribedChannels: new Set(),
        legacyHasSubscribers: false,
        hasSubscribers: false,
        isTurnActive: Boolean(item.isTurnActive),
        orphanTimer: null,
      };
      this.records.set(rec.sessionId, rec);
      this._writeRegistryMarkerSync(rec);
      this._syncOrphanTimer(rec);
    }
    if (this.records.size > 0) {
      void ensureZstdRepairMod().catch(ignoreCleanupError);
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
        if (!lstatSync(cand).isDirectory()) continue;
        const realCand = realpathSync(cand);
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
    const absTarget = resolve(dirPath.trim());
    const realTarget = safeRealpathLocal(absTarget) || absTarget;
    const base = basename(realTarget);
    if (!base.startsWith('ephem-')) return false;
    const allowedRoots = new Set();
    for (const candidate of [
      this.realEphemeralRootDir,
      this.ephemeralRootDir,
      this.realFallbackRootDir,
      this.fallbackEphemeralRootDir,
    ]) {
      if (!candidate) continue;
      allowedRoots.add(resolve(candidate));
      const realCand = safeRealpathLocal(candidate);
      if (realCand) allowedRoots.add(realCand);
    }
    const parentAbs = dirname(absTarget);
    const parentReal = dirname(realTarget);
    if (allowedRoots.has(parentReal) || allowedRoots.has(parentAbs)) {
      return true;
    }
    // Handle case where the scratch root directory itself (e.g. `/tmp/grassbag-ephemeral`) was
    // externally deleted on macOS (`/tmp` -> `/private/tmp`), so `realpathSync(parentAbs)` threw
    // ENOENT while `realpathSync(dirname(parentAbs))` still resolves `/private/tmp`.
    const grandParent = dirname(parentAbs);
    if (grandParent && grandParent !== parentAbs) {
      const realGrandParent = safeRealpathLocal(grandParent);
      if (realGrandParent) {
        const reconstructedParent = join(realGrandParent, basename(parentAbs));
        if (allowedRoots.has(reconstructedParent)) return true;
      }
    }
    return false;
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

  _ownsCleanup(record) {
    return verifiedOwner(record, this.dshHome, this._candidateScratchRoots(), this._candidateRegistryDirs(), this.realDshHome);
  }

  _markerPayload(meta) {
    if (!meta?.token || !this._candidateScratchRoots().some(root =>
      join(root, meta.token) === meta.workDir)) return null;
    try {
      const identity = scratchIdentity(meta.workDir);
      if (meta.identity && meta.identity !== identity) return null;
      meta.identity = identity;
      meta.bootId = this.bootId;
    } catch {
      return null;
    }
    const marker = {
      v: 2, identity: meta.identity,
      pid: process.pid, bootId: this.bootId,
      sessionId: meta.sessionId ?? null,
      childSessionIds: Array.from(meta.childSessionIds ?? []),
      workDir: meta.workDir, token: meta.token, dshHome: this.dshHome,
      createdAtMs: meta.createdAtMs,
      createdDigests: Array.from(meta.createdDigests ?? []),
      borrowedDigests: Array.from(meta.borrowedDigests ?? []),
    };
    return JSON.stringify({...marker,checksum:markerChecksum(marker)});
  }

  _writeRegistryMarkerSync(meta) {
    const payload = this._markerPayload(meta);
    if (!payload) return false;
    let lastErr = null;
    for (const regDir of this._candidateRegistryDirs()) {
      try {
        mkdirSync(regDir, { recursive: true, mode: 0o700 });
        directoryIdentity(regDir);
        writeFileAtomicSafeSync(this._registryFilePath(meta.token, regDir), payload, { ensureDir: false });
        return true;
      } catch (err) {
        lastErr = err;
      }
    }
    if (lastErr) {
      logSuppressed(this.logger, 'ephemeral', new Error('cleanup marker unavailable'), { level: 'debug', detail: 'writeRegistryMarkerSync failed' });
    }
    return false;
  }

  async _writeRegistryMarkerAsync(meta) {
    if (!meta?.token || this._disposed) return;
    const snapshotCreated = meta.createdDigests.size;
    const snapshotBorrowed = meta.borrowedDigests.size;
    const payload = this._markerPayload(meta);
    if (!payload) return;
    for (const regDir of this._candidateRegistryDirs()) {
      try {
        await mkdir(regDir, { recursive: true, mode: 0o700 });
        directoryIdentity(regDir);
        const target = this._registryFilePath(meta.token, regDir);
        let staleSnapshot = false;
        const published = await writeFileAtomicSafe(target, payload, {
          ensureDir: false,
          beforeRename: () => {
            // Do not resurrect a marker for an already closed session. Make the
            // final ownership check and publish atomic with respect to purge.
            if (this._disposed || this.records.get(meta.sessionId) !== meta) return false;
            // An upload can commit more digests while this async child-session
            // snapshot is being written. Never replace its newer cleanup marker.
            if (meta.createdDigests.size !== snapshotCreated || meta.borrowedDigests.size !== snapshotBorrowed) {
              staleSnapshot = true;
              return false;
            }
            return true;
          },
        });
        if (!published && staleSnapshot && !this._disposed && this.records.get(meta.sessionId) === meta) {
          this._writeRegistryMarkerSync(meta);
        }
        return;
      } catch (err) {
        logSuppressed(this.logger, 'ephemeral', err, { level: 'debug', detail: 'writeRegistryMarkerAsync failed' });
      }
    }
  }

  _removeRegistryMarkerSync(token) {
    if (!token) return;
    for (const regDir of this._candidateRegistryDirs()) {
      try {
        directoryIdentity(regDir);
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
  sweepOrphanedOnBoot({ periodic = false } = {}) {
    let sweptCount = 0;
    const markers = new Set();
    this.cleanupPending = false;
    const liveTokens = new Set();
    const liveIds = new Set();
    const protectedBootDigests = new Set();
    let hasActiveOtherProcess = false;
    for (const rec of this.records.values()) {
      if (rec.token) liveTokens.add(String(rec.token));
      if (rec.sessionId) liveIds.add(String(rec.sessionId));
      for (const cid of rec.childSessionIds ?? []) liveIds.add(String(cid));
      for (const hex of [...(rec.createdDigests ?? []), ...(rec.borrowedDigests ?? [])]) {
        protectedBootDigests.add(String(hex).toLowerCase());
      }
    }
    // Protect any ephemeral scratch directories still referenced by live in-memory DSH sessions
    // (e.g. when `dsh-gbridge` reloads without process restart).
    try {
      const liveRegistry = this._runtimeDeps?.ctx?.get?.('sessions');
      const liveSessions = typeof liveRegistry?.list === 'function'
        ? liveRegistry.list()
        : (typeof liveRegistry?.values === 'function' ? [...liveRegistry.values()] : []);
      for (const s of liveSessions ?? []) {
        const id = s?.sessionId ?? s?.id ?? s?.header?.id ?? s?.session?.id;
        if (id) liveIds.add(String(id));
        const cwd = String(s?.header?.cwd ?? s?.cwd ?? s?.session?.header?.cwd ?? '');
        if (!cwd || !this._isContainedScratchDir(cwd)) continue;
        const tok = basename(safeRealpathLocal(cwd) || resolve(cwd));
        if (tok.startsWith('ephem-')) liveTokens.add(tok);
      }
      const liveAgents = this._runtimeDeps?.ctx?.get?.('agents');
      const agentEntries = liveAgents instanceof Map
        ? [...liveAgents.values()]
        : (liveAgents?.store instanceof Map ? [...liveAgents.store.values()] : []);
      for (const a of agentEntries) {
        const id = a?.session?.id ?? a?.session?.header?.id ?? a?.id;
        if (id) liveIds.add(String(id));
      }
    } catch (err) {
      ignoreCleanupError(err);
      this.cleanupPending = true;
      return 0;
    }

    for (const regDir of this._candidateRegistryDirs()) {
      let markerNames = [];
      try {
        if (existsSync(regDir)) {
          directoryIdentity(regDir);
          markerNames = readdirSync(regDir).filter((n) => n.endsWith('.json'));
        }
      } catch {
        this.cleanupPending = true;
        markerNames = [];
      }

      for (const name of markerNames) {
        markers.add(name.slice(0,-5));
        const full = join(regDir, name);
        const copied = this._candidateRegistryDirs().some(dir => dir !== regDir && existsSync(join(dir, name)));
        const meta = copied ? null : readOwnerMarker(full, this.dshHome, this._candidateScratchRoots(), null, this.realDshHome);
        if (!meta) {
          // A foreign, corrupt or legacy-unverified marker is not permission
          // to remove anything. Retain it for repair without logging contents.
          if (/^ephem-[A-Za-z0-9_-]+\.json$/.test(name)) this.cleanupPending = true;
          continue;
        }
        const conflicting = [meta.sessionId, ...(meta.childSessionIds ?? [])]
          .some(id => id && (liveIds.has(id) || this._findRecordForSessionOrCwd(id)));
        const aliveWriter = writerMayBeAlive(meta.pid);
        if (conflicting || aliveWriter || liveTokens.has(meta.token)) {
          if (conflicting && !liveTokens.has(meta.token)) this.cleanupPending = true;
          if (aliveWriter) hasActiveOtherProcess = true;
          if (meta.token) liveTokens.add(String(meta.token));
          if (meta.sessionId) liveIds.add(String(meta.sessionId));
          for (const cid of meta.childSessionIds ?? []) liveIds.add(String(cid));
          for (const hex of [...(meta.createdDigests ?? []), ...(meta.borrowedDigests ?? [])]) {
            protectedBootDigests.add(String(hex).toLowerCase());
          }
          continue;
        }
        this._shredEntrySync({
          dshHome: this.dshHome,
          sessionIds: [
            ...(meta.sessionId ? [String(meta.sessionId)] : []),
            ...(Array.isArray(meta.childSessionIds) ? meta.childSessionIds.map(String) : []),
          ],
          workDir: meta.workDir,
          token: meta.token,
          createdAtMs: Number(meta.createdAtMs) || 0,
          createdDigests: Array.isArray(meta.createdDigests) ? meta.createdDigests : [],
          borrowedDigests: Array.isArray(meta.borrowedDigests) ? meta.borrowedDigests : [],
        });
        try { unlinkSync(full); } catch { this.cleanupPending = true; continue; }
        sweptCount += 1;
      }
    }

    // Never infer ownership from an unregistered UUID-shaped filename.
    // Allocation must publish a durable marker before returning a workspace.
    // Missing records are a warning only, never a reason to delete by name.
    for (const root of this._candidateScratchRoots()) {
      try {
        if (!existsSync(root)) continue;
        directoryIdentity(root);
        for (const dir of readdirSync(root, {withFileTypes:true})) {
          if (dir.isDirectory() && /^ephem-[0-9a-f-]{36}$/i.test(dir.name) &&
              !markers.has(dir.name) && !liveTokens.has(dir.name)) this.cleanupPending = true;
        }
      } catch { this.cleanupPending = true; }
    }

    if (!periodic) {
      const deletedSessionIds = new Set([
        ...this.deletedPersistentSessionIds,
        ...this.purgedSessionIds,
      ]);
      const projSweep = sweepOrphanedSessionProjcacheSync({
        dshHome: this.dshHome,
        ctx: this._runtimeDeps?.ctx ?? null,
        liveSessionIds: liveIds,
        deletedSessionIds,
        isEphemeralPathFn: (p) => this.isEphemeralWorkDir(p),
      });
      const flatScrubSids = new Set([...deletedSessionIds, ...projSweep.deletedSids]);
      if (flatScrubSids.size > 0) {
        scrubFlatStorageJsonFilesSync({
          dshHome: this.dshHome,
          targetSids: flatScrubSids,
          scrubWorkspaceJson: false,
        });
      }
      const reqImgSweep = sweepOrphanedRequestImagesSync({
        dshHome: this.dshHome,
        ctx: this._runtimeDeps?.ctx ?? null,
        protectedAttachmentDigests: protectedBootDigests,
        hasActiveSessions: liveIds.size > 0 || hasActiveOtherProcess,
        runtimeVariantToAttachment: this._variantToAttachment,
        decodeZstdFn: decodeZstdSyncOnDemand,
      });
      this.lastCacheSweepStats = {
        deletedProjcacheFiles: projSweep.deletedFiles,
        deletedRequestImages: reqImgSweep.deletedFiles,
        scrubbedUploadIndexRecords: reqImgSweep.scrubbedIndexRecords,
      };
    }

    this._reconcileDeferredUnarchivesAsync();
    return sweptCount;
  }

  allocateScratchDir({ preferFallbackRoot = false } = {}) {
    const token = `ephem-${randomUUID()}`;
    const primaryRoot = this.realEphemeralRootDir || this.ephemeralRootDir;
    const fallbackRoot = this.realFallbackRootDir || this.fallbackEphemeralRootDir;
    const rootsToTry = preferFallbackRoot
      ? [fallbackRoot, primaryRoot]
      : [primaryRoot, fallbackRoot];
    let rawDir = '';
    let lastErr = null;
    for (const candidateRoot of rootsToTry) {
      if (!candidateRoot) continue;
      try {
        const isFallback = candidateRoot === fallbackRoot || candidateRoot === this.fallbackEphemeralRootDir;
        if (isFallback) {
          const existingHome = lstatSync(this.dshHome, { throwIfNoEntry: false });
          if (existingHome && !existingHome.isDirectory()) continue;
          const existingFb = lstatSync(this.fallbackEphemeralRootDir, { throwIfNoEntry: false });
          if (existingFb && !existingFb.isDirectory()) continue;
        }
        mkdirSync(candidateRoot, { recursive: true, mode: 0o700 });
        if (!lstatSync(candidateRoot).isDirectory()) continue;
        const realRoot = realpathSync(candidateRoot);
        if (!lstatSync(realRoot).isDirectory()) continue;
        if (isFallback) {
          if (!lstatSync(this.dshHome).isDirectory()) continue;
          this.realFallbackRootDir = realRoot;
        }
        const candidateDir = join(realRoot, token);
        mkdirSync(candidateDir, { mode: 0o700 });
        rawDir = candidateDir;
        break;
      } catch (err) {
        lastErr = err;
      }
    }
    if (!rawDir) {
      throw lastErr || new Error('failed to allocate ephemeral scratch directory');
    }
    const workDir = realpathSync(rawDir);
    const createdAtMs = Date.now();
    const allocation = {
      token,
      sessionId: null,
      childSessionIds: [],
      workDir,
      createdAtMs,
      createdDigests: [],
    };
    if (!this._writeRegistryMarkerSync(allocation)) {
      this.abortPendingAllocation({ workDir, token, identity: allocation.identity });
      throw new Error('temporary cleanup registry unavailable');
    }
    return { workDir, token, createdAtMs, identity: allocation.identity };
  }

  abortPendingAllocation(alloc) {
    if (!alloc) return;
    try {
      if (!alloc.identity || alloc.identity !== scratchIdentity(alloc.workDir) ||
          !this._candidateScratchRoots().some(root => join(root, alloc.token) === alloc.workDir)) return;
      rmSync(alloc.workDir, { recursive: true, force: true });
      this._removeRegistryMarkerSync(alloc.token);
    } catch (err) {
      ignoreCleanupError(err);
    }
  }

  registerSession(sessionId, alloc, deps = null) {
    if (!sessionId || !alloc?.workDir) return null;
    if (deps) this._runtimeDeps = deps;
    const sid = String(sessionId);
    const existing = this.records.get(sid);
    if (existing && existing.workDir !== alloc.workDir) return null;
    if (existing?.orphanTimer) clearTimeout(existing.orphanTimer);
    const record = {
      sessionId: sid,
      workDir: alloc.workDir,
      token: alloc.token || basename(alloc.workDir),
      identity: alloc.identity,
      createdAtMs: alloc.createdAtMs || Date.now(),
      lease: randomUUID(),
      deliveries: new Map(),
      feedbackByMessageId: new Map(),
      createdDigests: new Set(),
      borrowedDigests: new Set(),
      baselineRequestImages: snapshotRequestImageHashesSync(this.dshHome),
      childSessionIds: new Set(),
      subscribedChannels: new Set(),
      legacyHasSubscribers: false,
      hasSubscribers: false,
      isTurnActive: false,
      orphanTimer: null,
    };
    if (!this._writeRegistryMarkerSync(record)) return null;
    this.records.set(sid, record);
    this._syncOrphanTimer(record);
    void ensureZstdRepairMod().catch(ignoreCleanupError);
    return record;
  }

  isEphemeralWorkDir(cwd) {
    if (typeof cwd !== 'string') return false;
    const trimmed = cwd.trim();
    if (!trimmed) return false;
    if (EPHEM_FAST_RE.test(trimmed.replace(/\\/g, '/'))) return true;
    const primaryRoot = this.realEphemeralRootDir || this.ephemeralRootDir;
    const fbRoot = this.realFallbackRootDir || this.fallbackEphemeralRootDir;
    const abs = resolve(trimmed);
    if (
      (primaryRoot && (abs === primaryRoot || abs.startsWith(`${primaryRoot}${sep}`))) ||
      (fbRoot && (abs === fbRoot || abs.startsWith(`${fbRoot}${sep}`)))
    ) {
      return true;
    }
    const resolved = safeRealpathLocal(abs);
    if (!resolved) return false;
    return Boolean(
      (primaryRoot && (resolved === primaryRoot || resolved.startsWith(`${primaryRoot}${sep}`))) ||
      (fbRoot && (resolved === fbRoot || resolved.startsWith(`${fbRoot}${sep}`))),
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
    const maybePath = (isAbsolute(trimmed) || trimmed.startsWith('/'))
      ? safeRealpathLocal(trimmed)
      : '';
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
    if (this.records.size === 0) return null;
    const sid = sessionId ? String(sessionId) : '';
    if (sid && this.records.has(sid)) return this.records.get(sid);
    const trimmedCwd = typeof cwd === 'string' ? cwd.trim() : '';
    let realCwd = null;
    for (const rec of this.records.values()) {
      if (sid && rec.childSessionIds.has(sid)) return rec;
      if (trimmedCwd) {
        // A display-path prefix is not authority: nested links may point
        // outside this workspace, and cached paths can outlive a swap.
        if (realCwd === null) {
          try { realCwd = realpathSync(trimmedCwd); } catch { realCwd = ''; }
        }
        if (realCwd && rec.workDir &&
            (realCwd === rec.workDir || realCwd.startsWith(rec.workDir + sep))) {
          if (isSafeSessionIdSegment(sid) && sid !== rec.sessionId && !rec.childSessionIds.has(sid)) {
            rec.childSessionIds.add(sid);
            void this._writeRegistryMarkerAsync(rec);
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

  isClosedOrDeletedSession(sessionId) {
    const sid = sessionId ? String(sessionId) : '';
    if (!sid) return false;
    return this.wasPurged(sid) || this.inFlightPurges.has(sid) || this.isDeletedSession(sid);
  }

  isHiddenOrDeletedSession(sessionId, cwd = '') {
    return this.isEphemeralSession(sessionId, cwd) || this.isDeletedSession(sessionId);
  }

  listEphemeralFeedback(sessionId) {
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec?.feedbackByMessageId) return [];
    return [...rec.feedbackByMessageId.values()].map((item) => ({ ...item }));
  }

  putEphemeralFeedback(sessionId, { messageId, rating, note, category } = {}) {
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec || !messageId) return { ok: true, ephemeral: true };
    const map = (rec.feedbackByMessageId ??= new Map());
    const prev = map.get(messageId);
    const entry = {
      sessionId: rec.sessionId,
      messageId,
      rating,
      version: String((Number(prev?.version ?? 0) || 0) + 1),
      updatedAt: Date.now(),
      ...(note ? { note } : {}),
      ...(category ? { category } : {}),
    };
    map.set(messageId, entry);
    return { ok: true, ephemeral: true, record: { ...entry } };
  }

  deleteEphemeralFeedback(sessionId, messageId) {
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec?.feedbackByMessageId || !messageId) return false;
    return rec.feedbackByMessageId.delete(messageId);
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
        // Use statSync (following symlinks) so dangling/broken symlinks never masquerade as
        // valid pre-existing attachments and skip ephemeral cleanup!
        statSync(p);
        return true;
      } catch {
        // Not present or broken symlink.
      }
    }
    return false;
  }

  _wasAttachmentCreatedSinceSync(hex, createdAtMs) {
    if (!createdAtMs || createdAtMs <= 0) return true;
    const attRoot = join(this.dshHome, 'attachments', 'v1');
    const prefix = hex.slice(0, 2);
    const candidates = [
      join(attRoot, 'objects', prefix, hex),
      join(attRoot, 'file-objects', prefix, hex),
      join(attRoot, 'blobs', prefix, hex),
      join(attRoot, 'files', prefix, hex),
    ];
    let foundAny = false;
    for (const p of candidates) {
      try {
        const st = statSync(p);
        foundAny = true;
        if (st.mtimeMs >= createdAtMs - 2000 || st.birthtimeMs >= createdAtMs - 2000) {
          return true;
        }
      } catch {
        // Ignore missing candidate.
      }
    }
    return !foundAny;
  }

  trackAttachmentDigest(sessionId, rawDigest) {
    if (!sessionId || typeof rawDigest !== 'string') return null;
    const hex = rawDigest.trim().toLowerCase();
    if (!HEX_64_RE.test(hex)) return null;
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec) return null;
    if (!this._wasAttachmentCreatedSinceSync(hex, rec.createdAtMs)) return null;
    if (!rec.createdDigests.has(hex)) {
      rec.createdDigests.add(hex);
      this._writeRegistryMarkerSync(rec);
    }
    return hex;
  }

  // Close can race a DSH file upload. Finish tracking newly created digests
  // before purge scans the blob store; never let a late write outlive cleanup.
  async uploadWhileActive(sessionId, write) {
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec) return write();
    const pending = rec.pendingUploads ??= new Set();
    const upload = Promise.resolve().then(write);
    pending.add(upload);
    try {
      const result = await upload;
      this.trackAttachmentUploadResult(sessionId, result);
      return result;
    } finally {
      pending.delete(upload);
    }
  }

  trackAttachmentUploadResult(sessionId, uploadResult) {
    if (!sessionId || !uploadResult || typeof uploadResult !== 'object') return [];
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec) return [];
    const found = new Set();
    const visit = (val, depth) => {
      if (depth > 4 || val == null) return;
      if (typeof val === 'string') {
        const trimmed = val.trim();
        const digest = trimmed.replace(/^sha256:/i, '');
        if (HEX_64_RE.test(digest)) {
          found.add(digest.toLowerCase());
          return;
        }
        ATTACHMENT_PATH_SCAN_RE.lastIndex = 0;
        let m;
        while ((m = ATTACHMENT_PATH_SCAN_RE.exec(trimmed)) !== null) {
          const hex = m[1].toLowerCase();
          if (HEX_64_RE.test(hex)) found.add(hex);
        }
        return;
      }
      if (Array.isArray(val)) {
        for (const item of val) visit(item, depth + 1);
        return;
      }
      if (typeof val === 'object') {
        for (const [k, v] of Object.entries(val)) {
          if (typeof v === 'string') {
            if (/^(?:sha256|digest|hash|attachmentId|fileId|receiptId|blobId|objectId|path|filePath)$/i.test(k)) {
              visit(v, depth + 1);
            }
          } else if (v && typeof v === 'object') {
            visit(v, depth + 1);
          }
        }
      }
    };
    visit(uploadResult, 0);
    let added = false;
    for (const hex of found) {
      if (rec.borrowedDigests.has(hex)) continue;
      if (!this._wasAttachmentCreatedSinceSync(hex, rec.createdAtMs)) continue;
      if (!rec.createdDigests.has(hex)) {
        rec.createdDigests.add(hex);
        added = true;
      }
    }
    if (added) {
      this._writeRegistryMarkerSync(rec);
    }
    return Array.from(found);
  }

  trackAttachmentBuffer(sessionId, buf) {
    if (!sessionId || !Buffer.isBuffer(buf) || buf.length === 0) return null;
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec) return null;
    const hex = createHash('sha256').update(buf).digest('hex').toLowerCase();
    if (!rec.createdDigests.has(hex) && !rec.borrowedDigests.has(hex)) {
      // When two private chats share a newly created object, each keeps it
      // alive until the last owner closes. Do not claim pre-existing files.
      const sharedPrivate = [...this.records.values()].some(owner => owner.createdDigests.has(hex));
      const target = sharedPrivate || !this._attachmentExistsSync(hex)
        ? rec.createdDigests : rec.borrowedDigests;
      target.add(hex);
      if (!this._writeRegistryMarkerSync(rec)) {
        target.delete(hex);
        throw new Error('temporary attachment cleanup registry unavailable');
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

  wasPurged(sessionId) {
    const sid = sessionId ? String(sessionId) : '';
    return Boolean(sid && this.purgedSessionIds.has(sid) && !this.records.has(sid));
  }

  _ensureScratchDirUsableSync(targetDir) {
    if (!targetDir || !this._isContainedScratchDir(targetDir)) throw new Error('invalid scratch path');
    const root = dirname(targetDir);
    // Use fresh, uncached filesystem identity for writes. A removed /tmp
    // root or session entry may have been replaced by a symbolic link.
    mkdirSync(root, { recursive: true, mode: 0o700 });
    if (realpathSync(root) !== root) throw new Error('scratch root changed');
    const st = lstatSync(targetDir, { throwIfNoEntry: false });
    if (st && !st.isDirectory()) {
      // Heal ordinary file collisions inside the owned slot. Never traverse
      // links or recursively remove an unverified path.
      if (!st.isFile()) throw new Error('invalid scratch entry');
      unlinkSync(targetDir);
    }
    if (!st?.isDirectory()) {
      mkdirSync(targetDir, { mode: 0o700 });
      return true;
    }
    if ((st.mode & 0o777) !== 0o700) chmodSync(targetDir, 0o700);
    accessSync(targetDir, fsConstants.R_OK | fsConstants.W_OK | fsConstants.X_OK);
    return false;
  }

  /**
   * Ensures an active ephemeral session's scratch directory exists on disk (`0o700`) and
   * refreshes its orphan TTL heartbeat. Never resurrects an explicitly/previously purged session.
   */
  ensureWorkDir(sessionId, { cwdHint = '', adoptLiveIfContained = false } = {}) {
    if (this._disposed) {
      return { ok: false, expired: true, recreated: false, workDir: '' };
    }
    const sid = sessionId ? String(sessionId) : '';
    if (sid && (this.inFlightPurges.has(sid) || this.wasPurged(sid))) {
      return { ok: false, expired: true, recreated: false, workDir: '' };
    }
    const rec = this._findRecordForSessionOrCwd(sid, cwdHint);
    if (rec && this.inFlightPurges.has(rec.sessionId)) {
      return { ok: false, expired: true, recreated: false, workDir: '' };
    }
    if (rec) {
      let recreated = false;
      try {
        const existing = lstatSync(rec.workDir, {throwIfNoEntry:false});
        if (existing?.isDirectory() && !this._ownsCleanup(rec)) {
          return { ok: false, expired: true, recreated: false, workDir: '' };
        }
        recreated = this._ensureScratchDirUsableSync(rec.workDir);
        if (recreated) {
          rec.identity = scratchIdentity(rec.workDir);
          if (!this._writeRegistryMarkerSync(rec)) throw new Error('cleanup registry unavailable');
        }
      } catch {
        return { ok: false, expired: true, recreated: false, workDir: '' };
      }
      this.touchActivity(rec.sessionId);
      return { ok: true, expired: false, recreated, workDir: rec.workDir };
    }

    if (adoptLiveIfContained && typeof cwdHint === 'string' && cwdHint.trim() && this._isContainedScratchDir(cwdHint)) {
      const targetDir = resolve(cwdHint.trim());
      let recreated = false;
      try {
        recreated = this._ensureScratchDirUsableSync(targetDir);
        const resolvedDir = safeRealpathLocal(targetDir) || targetDir;
        if (sid && !this.purgedSessionIds.has(sid) && !this.inFlightPurges.has(sid)) {
          this.registerSession(sid, {
            workDir: resolvedDir,
            token: basename(resolvedDir),
            createdAtMs: Date.now(),
          });
        }
        return { ok: true, expired: false, recreated, workDir: resolvedDir };
      } catch {
        return { ok: false, expired: true, recreated: false, workDir: '' };
      }
    }

    return { ok: true, expired: false, recreated: false, workDir: '' };
  }

  _hasAnySubscriber(rec) {
    if (!rec) return false;
    return Boolean(rec.legacyHasSubscribers || (rec.subscribedChannels && rec.subscribedChannels.size > 0));
  }

  touchActivity(sessionId) {
    if (this._disposed || !sessionId) return;
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec) return;
    this._syncOrphanTimer(rec);
  }

  noteChannelSubscribed(sessionId, channel) {
    if (this._disposed || !sessionId) return;
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec) return;
    if (!rec.subscribedChannels) rec.subscribedChannels = new Set();
    if (channel) {
      rec.subscribedChannels.add(String(channel));
    } else {
      rec.legacyHasSubscribers = true;
    }
    rec.hasSubscribers = this._hasAnySubscriber(rec);
    this._syncOrphanTimer(rec);
  }

  noteChannelUnsubscribed(sessionId, channel) {
    if (this._disposed || !sessionId) return;
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec) return;
    if (channel && rec.subscribedChannels) {
      rec.subscribedChannels.delete(String(channel));
    } else {
      rec.legacyHasSubscribers = false;
    }
    rec.hasSubscribers = this._hasAnySubscriber(rec);
    this._syncOrphanTimer(rec);
  }

  noteSubscriberChange(sessionId, { hasSubscribers, isTurnActive, channel } = {}) {
    if (this._disposed || !sessionId) return;
    const rec = this._findRecordForSessionOrCwd(sessionId);
    if (!rec) return;
    if (!rec.subscribedChannels) rec.subscribedChannels = new Set();
    if (typeof hasSubscribers === 'boolean') {
      if (channel) {
        if (hasSubscribers) rec.subscribedChannels.add(String(channel));
        else rec.subscribedChannels.delete(String(channel));
      } else {
        rec.legacyHasSubscribers = hasSubscribers;
        if (!hasSubscribers) rec.subscribedChannels.clear();
      }
      rec.hasSubscribers = this._hasAnySubscriber(rec);
    }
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
    rec.hasSubscribers = this._hasAnySubscriber(rec);
    if (rec.hasSubscribers) {
      rec.expiresAt = null;
      return;
    }
    // Merely touching a scratch directory, a delayed DSH callback or a
    // repeated plugin reload must not renew an abandoned conversation.
    rec.expiresAt ??= Date.now() + this.orphanTtlMs;
    rec.orphanTimer = setTimeout(() => {
      rec.orphanTimer = null;
      if (this._disposed || this.records.get(rec.sessionId) !== rec) return;
      if (this._hasAnySubscriber(rec)) return;
      this.purgeSession(rec.sessionId, this._runtimeDeps ?? {}).catch((err) => {
        logSuppressed(this.logger, 'ephemeral', err, { detail: `orphan purge failed for ${rec.sessionId}` });
      });
    }, Math.max(0, rec.expiresAt - Date.now()));
    rec.orphanTimer.unref?.();
  }

  async _harvestTranscriptDigestsFromDir(dirPath, createdAtMs, outSet, childSidsOut = null) {
    const harvested = new Set();
    await this._scanTranscriptTree(dirPath, { digestsOut: harvested, childSidsOut });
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
      join(attRoot, 'blobs', prefix, hex),
      join(attRoot, 'files', prefix, hex),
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

    const nextStream = hub?.upstreamStreams?.get?.(`session:${newSid}`);
    const nextChannels = new Set();
    if (nextStream?.subscribers?.size > 0) {
      nextChannels.add(`session:${newSid}`);
    }
    const nextRec = {
      sessionId: newSid,
      workDir: rec.workDir,
      token: rec.token,
      identity: rec.identity,
      createdAtMs: rec.createdAtMs,
      createdDigests: new Set(rec.createdDigests),
      borrowedDigests: new Set(rec.borrowedDigests ?? []),
      baselineRequestImages: rec.baselineRequestImages
        ? new Set(rec.baselineRequestImages)
        : snapshotRequestImageHashesSync(this.dshHome),
      childSessionIds: nextChildIds,
      lease: rec.lease,
      deliveries: new Map(),
      feedbackByMessageId: new Map(rec.feedbackByMessageId ?? []),
      subscribedChannels: nextChannels,
      legacyHasSubscribers: false,
      hasSubscribers: nextChannels.size > 0,
      isTurnActive: false,
      orphanTimer: null,
    };

    this.records.delete(rec.sessionId);
    this.records.delete(oldSid);
    this.records.set(newSid, nextRec);
    this._rememberPurged(oldSid);

    // Harvest any attachment digests referenced by `oldSid` (including in-memory live events)
    // BEFORE calling `session/delete` or detaching/purging `oldSid`.
    const oldTargetSet = new Set([oldSid]);
    const liveHarvestedForFork = new Set();
    harvestLiveSessionsInMemory(ctx, {
      targetSids: oldTargetSet,
      otherLiveSids: new Set([newSid]),
      digestsOut: liveHarvestedForFork,
    });
    for (const hex of liveHarvestedForFork) {
      if (!nextRec.createdAtMs || await this._wasAttachmentCreatedSince(hex, nextRec.createdAtMs)) {
        nextRec.createdDigests.add(hex);
      }
    }
    const sessionsRoot = join(this.dshHome, 'sessions');
    let slugEntries = [];
    try {
      slugEntries = await readdir(sessionsRoot, { withFileTypes: true });
    } catch {
      slugEntries = [];
    }
    const oldTargetDirNames = expandTargetSessionDirNames(oldTargetSet);
    if (isSafeSessionIdSegment(oldSid)) {
      for (const slugEnt of slugEntries) {
        if (slugEnt.isSymbolicLink() || slugEnt.name === '.segments') continue;
        const fullSlug = join(sessionsRoot, slugEnt.name);
        if (slugEnt.isFile()) {
          const stem = slugEnt.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
          if (oldTargetDirNames.has(slugEnt.name) || oldTargetDirNames.has(stem)) {
            await this._harvestTranscriptDigestsFromDir(fullSlug, nextRec.createdAtMs, nextRec.createdDigests);
          }
          continue;
        }
        if (!slugEnt.isDirectory()) continue;
        for (const candName of oldTargetDirNames) {
          const candidateSessionDir = join(fullSlug, candName);
          let exists = false;
          try {
            lstatSync(candidateSessionDir);
            exists = true;
          } catch {
            exists = false;
          }
          if (exists) {
            await this._harvestTranscriptDigestsFromDir(candidateSessionDir, nextRec.createdAtMs, nextRec.createdDigests);
          }
        }
      }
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
    clearSessionProjectionCacheDirtyTimers(ctx, new Set([oldSid]));
    await teardownLiveSessionsInMemoryAsync(ctx, new Set([oldSid]));
    // Allow any `session/disposed` async `flushSoft(session, 'detach')` listener to enqueue
    // onto `sessionProjectionCache`'s write chain before we delete `oldSid`.
    await new Promise((r) => setImmediate(r));
    const forkSqlitePurged = await purgeSqlitePersistenceAsync({
      dshHome: this.dshHome,
      ctx,
      targetSids: new Set([oldSid]),
      otherLiveSids: new Set([newSid, ...nextRec.childSessionIds]),
    });
    for (const hex of forkSqlitePurged.harvestedDigests) {
      if (!nextRec.createdAtMs || await this._wasAttachmentCreatedSince(hex, nextRec.createdAtMs)) {
        nextRec.createdDigests.add(hex);
      }
    }
    await purgeSqliteQueryIndexAsync({ dshHome: this.dshHome, ctx, targetSids: new Set([oldSid]) });
    purgeToolSpillsSync({ ctx, targetSids: new Set([oldSid]) });
    scrubFlatStorageJsonFilesSync({ dshHome: this.dshHome, targetSids: new Set([oldSid]) });
    await purgeSessionProjectionCacheAsync({
      dshHome: this.dshHome,
      ctx,
      targetSids: new Set([oldSid]),
    });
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
        if (!slugEnt.isDirectory() || slugEnt.name === '.segments') continue;
        for (const candName of oldTargetDirNames) {
          const candidateSessionDir = join(sessionsRoot, slugEnt.name, candName);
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
    }

    if (nextRec.workDir && !existsSync(nextRec.workDir) && this._isContainedScratchDir(nextRec.workDir)) {
      try {
        mkdirSync(nextRec.workDir, { recursive: true, mode: 0o700 });
      } catch (err) {
        ignoreCleanupError(err);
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

    if (rec?.pendingUploads?.size) await Promise.allSettled([...rec.pendingUploads]);
    const owned = () => rec && this.records.get(rec.sessionId) === rec && this._ownsCleanup(rec);
    const uncertain = () => {
      if (rec) this.cleanupPending = true;
      if (rec && this.records.get(rec.sessionId) === rec) {
        this.records.delete(rec.sessionId);
        this._rememberPurged(rec.sessionId);
      }
      return { purged: false, cleanupPending: true, sessionIds: [], deletedSessionDirs: 0,
        deletedWorkDir: false, deletedAttachments: 0 };
    };
    if (!owned()) return uncertain();

    // Snapshot OTHER live ephemeral sessions so purging an already-replaced forked session ID
    // (or sibling session sharing the same scratch dir after `replaceSessionOnFork`) can NEVER
    // drag a surviving live session into `targetSids` or delete its active `workDir`!
    const otherLiveSids = new Set();
    const otherLiveWorkDirs = new Set();
    const otherLiveTokens = new Set();
    for (const other of this.records.values()) {
      if (rec && other.sessionId === rec.sessionId) continue;
      otherLiveSids.add(other.sessionId);
      for (const childId of other.childSessionIds) otherLiveSids.add(childId);
      if (other.workDir) otherLiveWorkDirs.add(safeRealpathLocal(other.workDir) || other.workDir);
      if (other.token) otherLiveTokens.add(other.token);
    }

    const targetSids = new Set([sid]);
    if (rec) {
      targetSids.add(rec.sessionId);
      for (const childId of rec.childSessionIds) targetSids.add(childId);
    }

    const discoveredWorkDir = rec.workDir;
    const discoveredToken = rec.token;
    const createdAtMs = rec?.createdAtMs ?? 0;

    if (gateway?.has?.('session/list') && (rec || !this.purgedSessionIds.has(sid))) {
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
        if (!itemSid || otherLiveSids.has(itemSid)) continue;
        if (discoveredWorkDir && itemCwd) {
          let realCwd;
          try { realCwd = realpathSync(itemCwd); } catch { continue; }
          if (!isSafeSessionIdSegment(itemSid)) continue;
          if (targetSids.has(itemSid) && realCwd !== discoveredWorkDir &&
              !realCwd.startsWith(discoveredWorkDir + sep)) return uncertain();
          if (
            !otherLiveWorkDirs.has(realCwd) &&
            (realCwd === discoveredWorkDir ||
              realCwd.startsWith(discoveredWorkDir + sep))
          ) {
            targetSids.add(itemSid);
          }
        }
      }
    }
    const workDirOwnedByOtherLive = Boolean(
      (discoveredWorkDir && otherLiveWorkDirs.has(safeRealpathLocal(discoveredWorkDir) || discoveredWorkDir)) ||
      (discoveredToken && otherLiveTokens.has(discoveredToken)),
    );
    if (workDirOwnedByOtherLive || !owned()) return uncertain();

    const digestsToPurge = new Set(rec ? rec.createdDigests : []);
    // Harvest in-memory live `Session.snapshotEvents()` digests and child subagent IDs BEFORE teardown!
    const liveMemoryHarvest = harvestLiveSessionsInMemory(ctx, {
      targetSids,
      discoveredWorkDir,
      otherLiveSids,
      otherLiveWorkDirs,
    });
    for (const hex of liveMemoryHarvest.harvestedDigests) {
      if (!createdAtMs || await this._wasAttachmentCreatedSince(hex, createdAtMs)) {
        digestsToPurge.add(hex);
      }
    }
    const sessionsRoot = join(this.dshHome, 'sessions');
    const preScanEphemeralTranscripts = async () => {
      let initialSlugEntries = [];
      try {
        initialSlugEntries = await readdir(sessionsRoot, { withFileTypes: true });
      } catch {
        return;
      }
      const targetDirNames = expandTargetSessionDirNames(targetSids);
      for (const slugEnt of initialSlugEntries) {
        if (slugEnt.isSymbolicLink() || slugEnt.name === '.segments') continue;
        const slugPath = join(sessionsRoot, slugEnt.name);
        if (slugEnt.isFile()) {
          const stem = slugEnt.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
          if (targetDirNames.has(slugEnt.name) || targetDirNames.has(stem)) {
            await this._harvestTranscriptDigestsFromDir(slugPath, createdAtMs, digestsToPurge);
          }
          continue;
        }
        if (!slugEnt.isDirectory()) continue;
        if (targetDirNames.has(slugEnt.name)) {
          await this._harvestTranscriptDigestsFromDir(slugPath, createdAtMs, digestsToPurge);
          continue;
        }
        let innerEntries = [];
        try {
          innerEntries = await readdir(slugPath, { withFileTypes: true });
        } catch {
          innerEntries = [];
        }
        for (const inner of innerEntries) {
          if (inner.isSymbolicLink()) continue;
          const stem = inner.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
          if (targetDirNames.has(inner.name) || targetDirNames.has(stem)) {
            await this._harvestTranscriptDigestsFromDir(
              join(slugPath, inner.name),
              createdAtMs,
              digestsToPurge,
            );
          }
        }
      }
    };
    // Pre-harvest attachment digests from owned transcripts, never IDs from chat text
    // BEFORE `session/delete` removes `<dshHome>/sessions/**`, so transcoded images, phone
    // screenshots, and tool-generated attachments are NEVER orphaned in `<dshHome>/attachments/v1/`!
    await preScanEphemeralTranscripts();
    if (!owned()) return uncertain();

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
      hub?.purgeSession?.(targetSid);
      normalizer?.purgeSession?.(targetSid);
    }

    // Clear throttled projection-cache timers BEFORE tearing down live sessions,
    // then tear down live in-memory agents & sessions (`ctx.get('agents')`, `ctx.get('sessions')`,
    // and SQLite write handles) BEFORE purging `session_projcache` / SQLite / FTS / disk so
    // DSH's `session/disposed` async `flushSoft(session, 'detach')` cannot recreate projcache
    // after deletion!
    clearSessionProjectionCacheDirtyTimers(ctx, targetSids);
    await teardownLiveSessionsInMemoryAsync(ctx, targetSids);

    // Purge DSH 0.3.0+ SQLite segment persistence, harvesting any SQLite-stored attachment digests
    // and child subagent IDs first.
    const sqlitePurge = await purgeSqlitePersistenceAsync({
      dshHome: this.dshHome,
      ctx,
      targetSids,
      discoveredWorkDir,
      otherLiveSids,
      otherLiveWorkDirs,
    });
    for (const targetSid of targetSids) {
      this._rememberPurged(targetSid);
      hub?.purgeSession?.(targetSid);
      normalizer?.purgeSession?.(targetSid);
    }
    for (const hex of sqlitePurge.harvestedDigests) {
      if (!createdAtMs || await this._wasAttachmentCreatedSince(hex, createdAtMs)) {
        digestsToPurge.add(hex);
      }
    }
    // If SQLite discovery found additional child subagents, ensure they are torn down too.
    clearSessionProjectionCacheDirtyTimers(ctx, targetSids);
    await teardownLiveSessionsInMemoryAsync(ctx, targetSids);
    // Let any `session/disposed` async `flushSoft(session, 'detach')` enqueue onto
    // `sessionProjectionCache`'s write chain so our subsequent delete supersedes it.
    await new Promise((r) => setImmediate(r));

    // Purge SQLite FTS5 query index, tool output spill directories, flat JSON storage caches,
    // and per-record `storages/session_projcache/sessions/*.json` AFTER teardown!
    await purgeSqliteQueryIndexAsync({ dshHome: this.dshHome, ctx, targetSids });
    purgeToolSpillsSync({ ctx, targetSids });
    scrubFlatStorageJsonFilesSync({ dshHome: this.dshHome, targetSids });
    const projcachePurge = await purgeSessionProjectionCacheAsync({
      dshHome: this.dshHome,
      ctx,
      targetSids,
      workDir: discoveredWorkDir,
      otherLiveSids,
    });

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

    // Slugs are shared buckets. Only remove exact target transcript names.
    let deletedSessionDirs = Math.max(0, sqlitePurge.deletedSessions);
    let slugEntries = [];
    try {
      slugEntries = await readdir(sessionsRoot, { withFileTypes: true });
    } catch {
      slugEntries = [];
    }
    const finalTargetDirNames = expandTargetSessionDirNames(targetSids);
    for (const slugEnt of slugEntries) {
      if (slugEnt.name === '.segments') continue;
      const slugDir = join(sessionsRoot, slugEnt.name);
      if (slugEnt.isFile()) {
        const stem = slugEnt.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
        if (finalTargetDirNames.has(slugEnt.name) || finalTargetDirNames.has(stem)) {
          await this._harvestTranscriptDigestsFromDir(slugDir, createdAtMs, digestsToPurge);
          await rm(slugDir, { force: true }).catch(ignoreCleanupError);
          deletedSessionDirs += 1;
        }
        continue;
      }
      if (!slugEnt.isDirectory()) continue;
      if (finalTargetDirNames.has(slugEnt.name)) {
        await this._harvestTranscriptDigestsFromDir(slugDir, createdAtMs, digestsToPurge);
        await rm(slugDir, { recursive: true, force: true }).catch(ignoreCleanupError);
        deletedSessionDirs += 1;
        continue;
      }
      let innerEntries = [];
      try {
        innerEntries = await readdir(slugDir, { withFileTypes: true });
      } catch {
        innerEntries = [];
      }
      for (const inner of innerEntries) {
        const stem = inner.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
        if (!finalTargetDirNames.has(inner.name) && !finalTargetDirNames.has(stem)) continue;
        const candidatePath = join(slugDir, inner.name);
        await this._harvestTranscriptDigestsFromDir(candidatePath, createdAtMs, digestsToPurge);
        await rm(candidatePath, { recursive: true, force: true }).catch(ignoreCleanupError);
        deletedSessionDirs += 1;
      }
      await rmdir(slugDir).catch(ignoreCleanupError);
    }

    let deletedAttachments = 0;
    const protectedAttachmentDigests = new Set();
    for (const hex of rec?.borrowedDigests ?? []) {
      const norm = String(hex || '').toLowerCase();
      if (HEX_64_RE.test(norm)) protectedAttachmentDigests.add(norm);
      digestsToPurge.delete(norm);
    }
    for (const other of this.records.values()) {
      if (rec && other.sessionId === rec.sessionId) continue;
      for (const activeHex of [...other.createdDigests, ...(other.borrowedDigests ?? [])]) {
        const norm = String(activeHex || '').toLowerCase();
        if (HEX_64_RE.test(norm)) protectedAttachmentDigests.add(norm);
      }
    }
    // Also protect any attachment digests referenced by other live non-target in-memory sessions.
    try {
      const effectiveCtx = ctx ?? this._runtimeDeps?.ctx;
      const liveSessions = effectiveCtx?.get?.('sessions');
      const liveList = typeof liveSessions?.list === 'function' ? liveSessions.list() : null;
      if (Array.isArray(liveList)) {
        for (const entry of liveList) {
          const lSid = String(entry?.sessionId ?? entry?.id ?? '');
          if (lSid && targetSids.has(lSid)) continue;
          let serialized = '';
          try { serialized = JSON.stringify(entry); } catch { serialized = ''; }
          if (!serialized) continue;
          ATTACHMENT_ID_SCAN_RE.lastIndex = 0;
          let m;
          while ((m = ATTACHMENT_ID_SCAN_RE.exec(serialized)) !== null) {
            const hex = m[1].toLowerCase();
            if (HEX_64_RE.test(hex)) protectedAttachmentDigests.add(hex);
          }
        }
      }
    } catch (err) {
      ignoreCleanupError(err);
    }
    let exclusiveDigests = new Set();
    if (digestsToPurge.size > 0) {
      exclusiveDigests = await this._filterUnreferencedAttachmentDigests(digestsToPurge, targetSids, ctx);
      for (const hex of digestsToPurge) {
        if (!exclusiveDigests.has(hex)) protectedAttachmentDigests.add(hex);
      }
      if (exclusiveDigests.size > 0) {
        deletedAttachments = await this._purgeAttachmentDigests(exclusiveDigests);
      }
    }

    // Purge derived model request images in `<dshHome>/cache/attachments/request-images/`
    // and scrub matching mappings from `<dshHome>/llm-deepseek/files-v3.json`.
    let deletedRequestImages = 0;
    const reqImgVariants = collectSessionRequestImageHashesToPurgeSync({
      dshHome: this.dshHome,
      exclusiveDigests,
      protectedAttachmentDigests,
      baselineHashes: rec?.baselineRequestImages ?? null,
      createdAtMs,
      runtimeVariantToAttachment: this._variantToAttachment,
      runtimeAttachmentToVariants: this._attachmentToVariants,
      includeSessionLifetimeDiff: true,
    });
    if (reqImgVariants.size > 0) {
      deletedRequestImages = await purgeRequestImageHashesAsync({
        dshHome: this.dshHome,
        variantHashes: reqImgVariants,
      });
    }
    if (exclusiveDigests.size > 0 || reqImgVariants.size > 0) {
      scrubDeepSeekUploadIndexSync(this.dshHome, {
        removeAttachmentDigests: exclusiveDigests,
        removeVariantDigests: reqImgVariants,
      });
      this._forgetTrackedRequestVariants(reqImgVariants, exclusiveDigests);
    }

    let deletedWorkDir = false;
    if (!owned()) return uncertain();
    if (discoveredWorkDir && !workDirOwnedByOtherLive && this._isContainedScratchDir(discoveredWorkDir)) {
      try { await rm(discoveredWorkDir, { recursive: true, force: true }); } catch { return uncertain(); }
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
      deletedRequestImages,
      deletedProjcacheFiles: projcachePurge.deletedFiles,
    };
  }

  async _decodeTranscriptFileText(filePath) {
    let fh = null;
    let raw = null;
    try {
      if (!OPEN_NOFOLLOW && (await lstat(filePath)).isSymbolicLink()) return '';
      fh = await open(filePath, OPEN_READ_NONBLOCK_FLAGS);
      const st = await fh.stat();
      if (!st.isFile() || !Number.isFinite(st.size) || st.size <= 0 || st.size > MAX_TRANSCRIPT_READ_BYTES) {
        return '';
      }
      raw = await readFdBounded(fh, MAX_TRANSCRIPT_READ_BYTES);
    } catch {
      return '';
    } finally {
      if (fh) await fh.close().catch(ignoreCleanupError);
    }
    if (!raw || raw.length === 0) return '';
    if (!filePath.endsWith('.zstd')) return raw.toString('utf8');
    const { decodeConcatenatedZstdAsync } = await ensureZstdRepairMod();
    return decodeConcatenatedZstdAsync(raw);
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
      for (const activeHex of [...rec.createdDigests, ...(rec.borrowedDigests ?? [])]) {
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
            serialized = JSON.stringify(entry);
          } catch {
            serialized = '';
          }
          if (!serialized) continue;
          deleteMatchedDigestsFromText(serialized, remaining);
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
        if (ent.isSymbolicLink() || ent.name === '.segments') continue;
        if (excludedSids.has(ent.name)) continue;
        const stem = ent.name.replace(/\.jsonl(?:\.zstd)?$|\.meta\.json$|\.json$/i, '');
        if (excludedSids.has(stem)) continue;
        const full = join(dirPath, ent.name);
        if (ent.isDirectory()) {
          await walkSurviving(full, depth + 1);
        } else if (ent.isFile() && ent.name.includes('.jsonl')) {
          try {
            const text = await this._decodeTranscriptFileText(full);
            deleteMatchedDigestsFromText(text, remaining);
          } catch (err) {
            ignoreCleanupError(err);
          }
        }
      }
    };
    await walkSurviving(sessionsRoot, 0);
    if (remaining.size > 0) {
      await filterSurvivingSqliteAttachmentDigestsAsync({
        dshHome: this.dshHome,
        ctx: ctx ?? this._runtimeDeps?.ctx,
        remaining,
        excludedSids,
      });
    }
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
    if (!foundAnyTrace && existsSync(join(this.dshHome, 'sessions', '.segments', `${createHash('sha256').update(sid).digest('hex')}.json`))) {
      foundAnyTrace = true;
    }
    harvestLiveSessionsInMemory(ctx, { targetSids, digestsOut: candidateDigests });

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

    // 5. Clear projection-cache timers, tear down live sessions FIRST, drain any `session/disposed`
    //    async flush onto the write chain, THEN purge `session_projcache`, SQLite segment store,
    //    FTS5 query index, tool spills, and `<dshHome>/sessions/**`.
    clearSessionProjectionCacheDirtyTimers(ctx, targetSids);
    await teardownLiveSessionsInMemoryAsync(ctx, targetSids);
    const persistentSqlitePurge = await purgeSqlitePersistenceAsync({
      dshHome: this.dshHome,
      ctx,
      targetSids,
    });
    for (const hex of persistentSqlitePurge.harvestedDigests) {
      candidateDigests.add(hex);
    }
    clearSessionProjectionCacheDirtyTimers(ctx, targetSids);
    await teardownLiveSessionsInMemoryAsync(ctx, targetSids);
    await new Promise((r) => setImmediate(r));

    await purgeSqliteQueryIndexAsync({ dshHome: this.dshHome, ctx, targetSids });
    purgeToolSpillsSync({ ctx, targetSids });
    scrubFlatStorageJsonFilesSync({ dshHome: this.dshHome, targetSids });
    await purgeSessionProjectionCacheAsync({
      dshHome: this.dshHome,
      ctx,
      targetSids,
    });
    if (this.pendingDeferredUnarchiveIds.size > 0) {
      this._reconcileDeferredUnarchivesAsync();
    }

    let deletedSessionDirs = 0;
    let deletedSessionFiles = Math.max(0, persistentSqlitePurge.deletedSessions);
    const persistentTargetDirNames = expandTargetSessionDirNames(targetSids);
    const slugEntries = await matchSessionEntriesInDir(sessionsRoot);
    for (const slugEnt of slugEntries) {
      if (slugEnt.name === '.segments') continue;
      const slugPath = join(sessionsRoot, slugEnt.name);
      if (slugEnt.isDirectory()) {
        if (persistentTargetDirNames.has(slugEnt.name)) {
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
          if (!persistentTargetDirNames.has(inner.name) && !persistentTargetDirNames.has(stem)) continue;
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

    // 6. Garbage-collect `<dshHome>/attachments/v1/**`, derived `<dshHome>/cache/attachments/request-images/**`,
    //    and `<dshHome>/llm-deepseek/files-v3.json` entries referenced ONLY by deleted sessions.
    let deletedAttachments = 0;
    let deletedRequestImages = 0;
    if (candidateDigests.size > 0) {
      const exclusiveDigests = await this._filterUnreferencedAttachmentDigests(candidateDigests, targetSids, ctx);
      if (exclusiveDigests.size > 0) {
        deletedAttachments = await this._purgeAttachmentDigests(exclusiveDigests);
        const protectedAttachmentDigests = new Set();
        for (const hex of candidateDigests) {
          if (!exclusiveDigests.has(hex)) protectedAttachmentDigests.add(hex);
        }
        for (const activeRec of this.records.values()) {
          for (const hex of [...activeRec.createdDigests, ...(activeRec.borrowedDigests ?? [])]) {
            protectedAttachmentDigests.add(String(hex).toLowerCase());
          }
        }
        const reqImgVariants = collectSessionRequestImageHashesToPurgeSync({
          dshHome: this.dshHome,
          exclusiveDigests,
          protectedAttachmentDigests,
          runtimeVariantToAttachment: this._variantToAttachment,
          runtimeAttachmentToVariants: this._attachmentToVariants,
          includeSessionLifetimeDiff: false,
        });
        if (reqImgVariants.size > 0) {
          deletedRequestImages = await purgeRequestImageHashesAsync({
            dshHome: this.dshHome,
            variantHashes: reqImgVariants,
          });
        }
        scrubDeepSeekUploadIndexSync(this.dshHome, {
          removeAttachmentDigests: exclusiveDigests,
          removeVariantDigests: reqImgVariants,
        });
        this._forgetTrackedRequestVariants(reqImgVariants, exclusiveDigests);
      }
    }

    return {
      purged: true,
      sessionIds: Array.from(targetSids),
      deletedSessionDirs,
      deletedSessionFiles,
      deletedAttachments,
      deletedRequestImages,
      archived: usedArchiveFallback,
      result: upstreamResult,
    };
  }

  _filterUnreferencedAttachmentDigestsSync(candidateDigests, excludedSidsSet, home) {
    return filterUnreferencedAttachmentDigestsStaticSync(
      candidateDigests,
      excludedSidsSet,
      home,
      this.records.values(),
    );
  }

  _shredEntrySync({
    dshHome,
    sessionIds = [],
    workDir = '',
    token = '',
    createdAtMs = 0,
    createdDigests = [],
    borrowedDigests = [],
    baselineRequestImages = null,
  }) {
    shredEntryStaticSync({
      dshHome: dshHome || this.dshHome,
      sessionIds,
      workDir,
      token,
      createdAtMs,
      createdDigests,
      borrowedDigests,
      baselineRequestImages,
      runtimeVariantToAttachment: this._variantToAttachment,
      runtimeAttachmentToVariants: this._attachmentToVariants,
      scratchRoots: this._candidateScratchRoots(),
      activeRecords: this.records.values(),
    });
  }

  _shredAllActiveSync() {
    for (const rec of [...this.records.values()]) {
      if (rec.orphanTimer) {
        clearTimeout(rec.orphanTimer);
        rec.orphanTimer = null;
      }
      if (!this._ownsCleanup(rec)) {
        this.cleanupPending = true;
        this.records.delete(rec.sessionId);
        continue;
      }
      this._shredEntrySync({
        dshHome: this.dshHome,
        sessionIds: [rec.sessionId, ...rec.childSessionIds],
        workDir: rec.workDir,
        token: rec.token,
        createdAtMs: rec.createdAtMs,
        createdDigests: [...rec.createdDigests],
        borrowedDigests: [...rec.borrowedDigests],
        baselineRequestImages: rec.baselineRequestImages ?? null,
      });
      this._removeRegistryMarkerSync(rec.token);
      this.records.delete(rec.sessionId);
    }
  }

  dispose({ preserveActive = false } = {}) {
    if (this._disposed) return;
    this._disposed = true;
    if (this._periodicSweepTimer) {
      clearInterval(this._periodicSweepTimer);
      this._periodicSweepTimer = null;
    }
    this._clearGuardDisposers();
    this._runtimeDeps = null;
    this.cleanupHooks.length = 0;
    process.removeListener('exit', this._exitHandler);
    if (preserveActive && this.records.size > 0) {
      const stashByHome = (globalThis[HOT_RELOAD_STASH_KEY] ??= new Map());
      const scratchRoots = this._candidateScratchRoots();
      const registryDirs = this._candidateRegistryDirs();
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
          identity: rec.identity,
          bootId: rec.bootId,
          createdAtMs: rec.createdAtMs,
          createdDigests: [...rec.createdDigests],
          borrowedDigests: [...(rec.borrowedDigests ?? [])],
          baselineRequestImages: rec.baselineRequestImages ? [...rec.baselineRequestImages] : null,
          childSessionIds: [...rec.childSessionIds],
          isTurnActive: rec.isTurnActive,
          lease: rec.lease,
          deliveries: rec.deliveries,
          expiresAt: rec.expiresAt ?? (this.orphanTtlMs > 0 ? Date.now() + this.orphanTtlMs : null),
          scratchRoots,
          registryDirs,
        });
      }
      stashByHome.set(this.dshHome, stashed);
      // A plugin can unload without a successor. Bound that handoff too,
      // rather than retaining the scratch directory until process exit.
      for (const item of stashed) {
        if (item.expiresAt == null) continue;
        item.timer = setTimeout(() => {
          const current = stashByHome.get(item.dshHome);
          if (current !== stashed || !current.includes(item)) return;
          current.splice(current.indexOf(item), 1);
          if (current.length === 0) stashByHome.delete(item.dshHome);
          shredStashedSession(item, current);
        }, Math.max(0, item.expiresAt - Date.now()));
        item.timer.unref?.();
      }
      this.records.clear();
      if (!globalThis[HOT_RELOAD_EXIT_HOOK_KEY]) {
        globalThis[HOT_RELOAD_EXIT_HOOK_KEY] = true;
        process.once('exit', shredHotReloadStashOnProcessExit);
      }
      return;
    }
    this._shredAllActiveSync();
  }
}
