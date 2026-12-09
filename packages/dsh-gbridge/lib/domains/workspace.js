import { execFile } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { createReadStream, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { readFile, stat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { createInterface } from 'node:readline';
import { Transform } from 'node:stream';
import { promisify } from 'node:util';
import { DEFAULT_MAX_UPLOAD_BYTES, GbridgeError, readJsonBody, sendBinary, sendJson } from '../http-util.js';
import { isEphemeralScratchPath } from '../ephemeral-sessions.js';
import { logSuppressed } from '../diagnostics.js';

let archiveInspectorModulePromise = null;
function loadArchiveInspector() {
  if (!archiveInspectorModulePromise) {
    archiveInspectorModulePromise = import('../archive-inspector.js');
  }
  return archiveInspectorModulePromise;
}

const execFileAsync = promisify(execFile);

function assertContainedWorkspacePath(baseDir, requestedPath) {
  const realBase = safeRealpath(baseDir);
  if (!realBase) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'workspace base directory could not be resolved');
  }
  const cleanRel = typeof requestedPath === 'string' && requestedPath.trim() ? requestedPath.trim() : '.';
  const candidate = isAbsolute(cleanRel) ? resolve(cleanRel) : resolve(realBase, cleanRel);
  // Check both lexical resolution and symlink-resolved target when it exists.
  const relLex = relative(realBase, candidate);
  if (relLex === '..' || relLex.startsWith('..' + sep) || isAbsolute(relLex)) {
    throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'requested path escapes workspace root');
  }
  const realTarget = safeRealpath(candidate);
  if (realTarget !== realBase && !realTarget.startsWith(realBase + sep)) {
    throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'resolved symlink escapes workspace root');
  }
  return { realBase, fullPath: realTarget };
}

function expandHomePath(p) {
  if (typeof p !== 'string') return '';
  const trimmed = p.trim();
  if (!trimmed) return '';
  if (trimmed === '~') return homedir();
  if (trimmed.startsWith('~/') || trimmed.startsWith('~\\')) {
    return join(homedir(), trimmed.slice(2));
  }
  return trimmed;
}

const SAFE_REALPATH_CACHE = new Map(); // abs -> { ts, value }
const SAFE_REALPATH_TTL_MS = 10_000;
const SAFE_REALPATH_MAX = 512;

function safeRealpath(p) {
  const expanded = expandHomePath(p);
  if (!expanded) return '';
  const abs = resolve(expanded);
  const now = Date.now();
  const cached = SAFE_REALPATH_CACHE.get(abs);
  if (cached && (now - cached.ts) < SAFE_REALPATH_TTL_MS) {
    return cached.value;
  }
  let resolved;
  try {
    resolved = realpathSync(abs);
  } catch {
    // Walk up until the deepest existing ancestor is realpath'd so non-existent paths beneath
    // a symlink pointing outside the workspace root cannot bypass containment checks.
    const trailing = [];
    let cur = abs;
    resolved = abs;
    while (true) {
      const parent = dirname(cur);
      if (parent === cur) break;
      trailing.unshift(basename(cur));
      cur = parent;
      try {
        const realAncestor = realpathSync(cur);
        resolved = join(realAncestor, ...trailing);
        break;
      } catch (_ancestorMissing) {
        // Keep walking up until an existing ancestor directory is found.
      }
    }
  }
  if (SAFE_REALPATH_CACHE.size >= SAFE_REALPATH_MAX) {
    const firstKey = SAFE_REALPATH_CACHE.keys().next().value;
    if (firstKey !== undefined) SAFE_REALPATH_CACHE.delete(firstKey);
  }
  SAFE_REALPATH_CACHE.set(abs, { ts: now, value: resolved });
  return resolved;
}

function parseIntClamped(raw, fallback, min, max) {
  const n = Number(raw);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, Math.round(n)));
}

function normalizeExplicitWorkspace(w) {
  if (!w || typeof w !== 'object') return null;
  const id = String(w.workspaceId ?? w.id ?? '');
  const path = String(w.path ?? w.rootPath ?? w.cwd ?? '');
  if (!id && !path) return null;
  const sessionIds = Array.isArray(w.sessionIds) ? w.sessionIds.map(String) : [];
  const name = String(w.title ?? w.name ?? (basename(path) || path || id));
  return {
    id: id || path,
    workspaceId: id || undefined,
    name,
    title: name,
    path,
    rootPath: path,
    sessionIds,
    sessionCount: sessionIds.length,
    createdAt: w.createdAt ?? undefined,
    updatedAt: w.updatedAt ?? undefined,
    explicit: true,
    source: 'workspace-registry',
  };
}

/**
 * Authoritative snapshot of explicit DSH Workspaces + archived/pinned session sets.
 * Reads directly from `ctx.workspaceRegistry` when available (instant & exact),
 * falling back to `workspace/follow` baseline frame (`frame.value.items`).
 */
export async function readWorkspaceRegistrySnapshot(ctx, gateway, peer) {
  const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
  if (reg && typeof reg.list === 'function') {
    const items = reg.list()
      .map((ws) => normalizeExplicitWorkspace({
        workspaceId: String(ws.id),
        path: ws.path,
        title: ws.title,
        sessionIds: Array.isArray(ws.sessionIds) ? [...ws.sessionIds] : [],
        createdAt: ws.createdAt,
        updatedAt: ws.updatedAt,
      }))
      .filter(Boolean);
    return {
      workspaces: items,
      archivedSessionIds: Array.isArray(reg.archivedSessionIds) ? reg.archivedSessionIds.map(String) : [],
      pinnedSessionIds: Array.isArray(reg.pinnedSessionIds) ? reg.pinnedSessionIds.map(String) : [],
    };
  }
  if (gateway?.has('workspace/follow')) {
    const frame = await readFirstStreamFrame(gateway, 'workspace/follow', {}, peer).catch(() => null);
    const val = frame?.value && typeof frame.value === 'object' ? frame.value : frame;
    const rawList = Array.isArray(val?.items)
      ? val.items
      : (Array.isArray(val?.workspaces)
          ? val.workspaces
          : (Array.isArray(frame?.items) ? frame.items : (Array.isArray(frame) ? frame : [])));
    const workspaces = rawList.map(normalizeExplicitWorkspace).filter(Boolean);
    const archivedSessionIds = Array.isArray(val?.archivedSessionIds) ? val.archivedSessionIds.map(String) : [];
    const pinnedSessionIds = Array.isArray(val?.pinnedSessionIds) ? val.pinnedSessionIds.map(String) : [];
    return { workspaces, archivedSessionIds, pinnedSessionIds };
  }
  return { workspaces: [], archivedSessionIds: [], pinnedSessionIds: [] };
}

/**
 * Ensure a real explicit DSH Workspace exists for `dirPath` (reusing existing one by canonical path).
 */
export async function ensureExplicitWorkspaceForPath(ctx, gateway, dirPath, { title, peer } = {}) {
  const clean = typeof dirPath === 'string' ? dirPath.trim() : '';
  if (!clean) return null;
  const canonical = safeRealpath(clean);
  const snap = await readWorkspaceRegistrySnapshot(ctx, gateway, peer);
  const existing = snap.workspaces.find((w) => safeRealpath(w.path) === canonical || w.path === clean);
  if (existing) return existing;

  const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
  if (reg && typeof reg.create === 'function') {
    try {
      const created = await reg.create(canonical, title ? { title } : undefined);
      return normalizeExplicitWorkspace({
        workspaceId: String(created.id),
        path: created.path,
        title: created.title,
        sessionIds: Array.isArray(created.sessionIds) ? [...created.sessionIds] : [],
      });
    } catch (err) {
      logSuppressed(ctx?.logger, 'workspace', err, { detail: `workspaceRegistry.create failed for ${canonical}` });
    }
  }

  if (gateway?.has('workspace/create')) {
    try {
      const created = await gateway.call('workspace/create', {
        path: canonical,
        ...(title ? { title } : {}),
      }, { peer });
      return normalizeExplicitWorkspace(created?.workspace ?? created);
    } catch (err) {
      logSuppressed(ctx?.logger, 'workspace', err, { detail: `workspace/create RPC failed for ${canonical}` });
    }
  }
  return null;
}

function fallbackBrowseDir(targetPath, { relativeTo = null, includeDotfiles = false } = {}) {
  const expanded = expandHomePath(targetPath);
  const dir = resolve(expanded || homedir());
  const relRoot = relativeTo ? safeRealpath(relativeTo) : null;
  const dirents = readdirSync(dir, { withFileTypes: true });
  const entries = dirents
    .filter((d) => {
      if (d.name === '.git' || d.name === 'node_modules') return !includeDotfiles ? false : d.name !== '.git';
      return includeDotfiles ? true : !d.name.startsWith('.');
    })
    .map((d) => {
      const absPath = join(dir, d.name);
      const entryPath = relRoot ? relative(relRoot, absPath).replace(/\\/g, '/') : absPath;
      return {
        name: d.name,
        path: entryPath,
        kind: d.isDirectory() ? 'directory' : (d.isSymbolicLink() ? 'symlink' : 'file'),
      };
    })
    .sort((a, b) => (a.kind === 'directory' ? -1 : 1) - (b.kind === 'directory' ? -1 : 1) || a.name.localeCompare(b.name));
  const parent = dirname(dir);
  return { path: dir, parent: parent === dir ? null : parent, home: homedir(), entries, source: 'gbridge-fs-fallback' };
}

async function readFirstStreamFrame(gateway, endpoint, args, peer, timeoutMs = 1500) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const iterable = await gateway.openStream(endpoint, args, { signal: controller.signal, peer });
    for await (const frame of iterable) {
      controller.abort();
      return frame;
    }
    return null;
  } finally {
    clearTimeout(timer);
  }
}

function formatDiffHunksToPatch(file) {
  if (typeof file?.patch === 'string' && file.patch.length > 0) return file.patch;
  if (file?.binary) return 'Binary file changed';
  if (file?.oversized) return 'File exceeds diff preview size limit';
  const hunks = Array.isArray(file?.hunks) ? file.hunks : [];
  if (hunks.length === 0) return '';
  const lines = [];
  for (const h of hunks) {
    const oldStart = Number(h?.oldStart ?? 1);
    const oldLines = Number(h?.oldLines ?? 0);
    const newStart = Number(h?.newStart ?? 1);
    const newLines = Number(h?.newLines ?? 0);
    lines.push(`@@ -${oldStart},${oldLines} +${newStart},${newLines} @@`);
    if (Array.isArray(h?.lines)) {
      for (const l of h.lines) lines.push(String(l));
    }
  }
  return lines.join('\n');
}

function normalizeDiffFile(file) {
  if (!file || typeof file !== 'object') return null;
  const path = String(file.path ?? file.file ?? '');
  if (!path) return null;
  const patch = formatDiffHunksToPatch(file);
  let additions = Number(file.additions ?? file.added ?? 0);
  let deletions = Number(file.deletions ?? file.removed ?? 0);
  if (additions === 0 && deletions === 0 && patch) {
    for (const line of patch.split('\n')) {
      if (line.startsWith('+') && !line.startsWith('+++')) additions += 1;
      else if (line.startsWith('-') && !line.startsWith('---')) deletions += 1;
    }
  }
  return {
    path,
    previousPath: file.previousPath ?? null,
    status: String(file.status ?? 'modified'),
    binary: Boolean(file.binary),
    oversized: Boolean(file.oversized),
    untracked: Boolean(file.untracked),
    additions,
    deletions,
    hunks: Array.isArray(file.hunks) ? file.hunks : [],
    patch,
  };
}

function splitUnifiedGitDiffByFile(rawDiff) {
  const map = new Map();
  if (!rawDiff || typeof rawDiff !== 'string') return map;
  const sections = rawDiff.split(/(?=^diff --git )/m);
  for (const sec of sections) {
    if (!sec.startsWith('diff --git ')) continue;
    const nl = sec.indexOf('\n');
    const header = nl >= 0 ? sec.slice(0, nl) : sec;
    // Parse `diff --git a/<old> b/<new>` or quoted paths
    let fileKey = null;
    const plusMatch = /^\+\+\+\s+(?:b\/)?"?([^\n"]+)"?$/m.exec(sec);
    if (plusMatch && plusMatch[1] && plusMatch[1] !== '/dev/null') {
      fileKey = plusMatch[1].replace(/^b\//, '');
    } else {
      const minusMatch = /^---\s+(?:a\/)?"?([^\n"]+)"?$/m.exec(sec);
      if (minusMatch && minusMatch[1] && minusMatch[1] !== '/dev/null') {
        fileKey = minusMatch[1].replace(/^a\//, '');
      } else {
        const parts = header.slice('diff --git '.length).split(' b/');
        if (parts.length >= 2) fileKey = parts[parts.length - 1].replace(/^"|"$/g, '');
      }
    }
    if (fileKey) {
      const prev = map.get(fileKey);
      map.set(fileKey, prev ? `${prev}\n${sec}` : sec);
    }
  }
  return map;
}

async function runGitAsync(args, execOpts) {
  const { stdout } = await execFileAsync('git', args, execOpts);
  return typeof stdout === 'string' ? stdout : String(stdout ?? '');
}

async function fallbackGitDiff(dirPath, scope = 'uncommitted') {
  const dir = safeRealpath(dirPath);
  if (!dir || !existsSync(dir)) return { base: null, source: 'git-cli', files: [] };
  const execOpts = { cwd: dir, encoding: 'utf8', timeout: 3500, maxBuffer: 8 * 1024 * 1024 };
  try {
    const inside = (await runGitAsync(['rev-parse', '--is-inside-work-tree'], execOpts)).trim();
    if (inside !== 'true') return { base: null, source: 'git-cli', files: [] };
  } catch {
    return { base: null, source: 'git-cli', files: [] };
  }
  let statusOut = '';
  try {
    statusOut = await runGitAsync(['-c', 'core.quotepath=false', 'status', '--porcelain=v1', '-uall'], execOpts);
  } catch {
    return { base: null, source: 'git-cli', files: [] };
  }

  // Run ONE batched async git diff instead of up to 80 blocking execFileSync calls (prevents Node event-loop freeze under PRoot!).
  let combinedDiffOut = '';
  try {
    if (scope === 'staged') {
      combinedDiffOut = await runGitAsync(['-c', 'core.quotepath=false', 'diff', '--cached'], execOpts);
    } else if (scope === 'unstaged') {
      combinedDiffOut = await runGitAsync(['-c', 'core.quotepath=false', 'diff'], execOpts);
    } else {
      try {
        combinedDiffOut = await runGitAsync(['-c', 'core.quotepath=false', 'diff', 'HEAD'], execOpts);
      } catch {
        const [stagedPart, unstagedPart] = await Promise.all([
          runGitAsync(['-c', 'core.quotepath=false', 'diff', '--cached'], execOpts).catch(() => ''),
          runGitAsync(['-c', 'core.quotepath=false', 'diff'], execOpts).catch(() => ''),
        ]);
        combinedDiffOut = [stagedPart, unstagedPart].filter(Boolean).join('\n');
      }
    }
  } catch (_gitDiffErr) {
    // Fallback to status-only file entries when git diff exits non-zero (e.g. unborn repo/timeout).
  }
  const diffByFile = splitUnifiedGitDiffByFile(combinedDiffOut);

  const files = [];
  const rawLines = statusOut.split('\n').filter((l) => l.length >= 4);
  for (const line of rawLines) {
    if (files.length >= 80) break;
    const xy = line.slice(0, 2);
    const x = xy[0];
    const y = xy[1];
    const untracked = xy === '??';
    if (scope === 'staged' && (untracked || x === ' ' || x === '?')) continue;
    if (scope === 'unstaged' && !untracked && y === ' ') continue;
    let filePath = line.slice(3).replace(/\r$/, '');
    let previousPath = null;
    if (filePath.includes(' -> ')) {
      const parts = filePath.split(' -> ');
      previousPath = parts[0].replace(/^"|"$/g, '');
      filePath = parts[parts.length - 1].replace(/^"|"$/g, '');
    } else {
      filePath = filePath.replace(/^"|"$/g, '');
    }
    const statusChar = scope === 'staged' ? x : (scope === 'unstaged' ? y : xy);
    let status = 'modified';
    if (untracked || statusChar.includes('A')) status = 'added';
    else if (statusChar.includes('D')) status = 'deleted';
    else if (statusChar.includes('R')) status = 'renamed';

    let patch = '';
    let binary = false;
    let oversized = false;
    let additions = 0;
    let deletions = 0;
    if (untracked) {
      try {
        const { fullPath } = assertContainedWorkspacePath(dir, filePath);
        const lst = lstatSync(fullPath);
        if (lst.isSymbolicLink()) {
          patch = 'Symlink added';
        } else if (lst.isFile() && lst.size > 64 * 1024) {
          oversized = true;
          patch = 'File exceeds 64 KB preview limit';
        } else if (lst.isFile()) {
          const buf = await readFile(fullPath);
          if (buf.includes(0)) {
            binary = true;
            patch = 'Binary file added';
          } else {
            const textLines = buf.toString('utf8').split('\n');
            additions = textLines.length;
            const preview = textLines.slice(0, 120).map((l) => `+${l}`);
            if (textLines.length > 120) preview.push(`... (+${textLines.length - 120} more lines)`);
            patch = `@@ -0,0 +1,${textLines.length} @@\n${preview.join('\n')}`;
          }
        }
      } catch (_untrackedReadErr) {
        // Untracked file removed or unreadable mid-diff; emit status metadata without inline patch.
      }
    } else {
      const diffOut = diffByFile.get(filePath) ?? (previousPath ? diffByFile.get(previousPath) : '') ?? '';
      if (/Binary files .* differ/.test(diffOut)) {
        binary = true;
        patch = 'Binary file changed';
      } else if (diffOut) {
        const patchLines = diffOut.split('\n');
        const hunkStart = patchLines.findIndex((l) => l.startsWith('@@ '));
        const bodyLines = hunkStart >= 0 ? patchLines.slice(hunkStart) : patchLines;
        for (const pl of bodyLines) {
          if (pl.startsWith('+') && !pl.startsWith('+++')) additions += 1;
          else if (pl.startsWith('-') && !pl.startsWith('---')) deletions += 1;
        }
        patch = bodyLines.slice(0, 300).join('\n').trim();
      }
    }
    files.push({
      path: filePath,
      previousPath,
      status,
      binary,
      oversized,
      untracked,
      additions,
      deletions,
      hunks: [],
      patch,
    });
  }
  return { base: null, source: 'git-cli', files };
}

async function listRecentSessionIds(gateway, peer, limit = 8, ephemeralSessions = null) {
  if (!gateway?.has('session/list')) return [];
  const raw = await gateway.call('session/list', {}, { peer }).catch(() => null);
  const rawList = Array.isArray(raw)
    ? raw
    : (Array.isArray(raw?.items) ? raw.items : (Array.isArray(raw?.sessions) ? raw.sessions : []));
  const list = ephemeralSessions ? ephemeralSessions.filterRawSessions(rawList) : rawList;
  return list
    .filter((s) => !isEphemeralScratchPath(s?.cwd ?? s?.projections?.values?.workingDirectory ?? ''))
    .map((s) => ({
      id: String(s?.sessionId ?? s?.id ?? ''),
      updatedAt: Number(s?.updatedAt ?? s?.createdAt ?? 0),
    }))
    .filter((s) => s.id)
    .sort((a, b) => b.updatedAt - a.updatedAt)
    .slice(0, limit)
    .map((s) => s.id);
}

function resolveDefaultTimeZone(body) {
  const tz = body?.timeZone ?? body?.time_zone ?? body?.timezone;
  if (typeof tz === 'string' && tz.trim()) return tz.trim();
  try {
    const resolved = Intl.DateTimeFormat().resolvedOptions().timeZone;
    if (resolved && resolved.includes('/')) return resolved;
  } catch (_intlErr) {
    // Minimal ICU build without host TZ database; fall back to UTC.
  }
  return 'UTC';
}

function resolveScheduleTiming(body) {
  if (body?.timing && typeof body.timing === 'object' && typeof body.timing.kind === 'string') {
    return body.timing;
  }
  const tz = resolveDefaultTimeZone(body);
  if (body?.everySeconds != null || body?.every_seconds != null) {
    const secs = parseIntClamped(body.everySeconds ?? body.every_seconds, 60, 60, 31536000);
    return { kind: 'every', every_seconds: secs };
  }
  if (body?.afterSeconds != null || body?.after_seconds != null) {
    const secs = parseIntClamped(body.afterSeconds ?? body.after_seconds, 10, 10, 31536000);
    return { kind: 'after', after_seconds: secs };
  }
  if (typeof body?.dailyTime === 'string' && body.dailyTime.trim()) {
    return { kind: 'daily', daily: { time: body.dailyTime.trim(), time_zone: tz } };
  }
  const rawExpr = String(body?.cronExpr ?? body?.cron ?? body?.expression ?? '').trim();
  if (rawExpr) {
    return { kind: 'cron', cron: { expression: rawExpr, time_zone: tz } };
  }
  return undefined;
}

function resolveScheduleTarget(body) {
  if (body?.target && typeof body.target === 'object' && typeof body.target.kind === 'string') {
    return body.target;
  }
  if (typeof body?.sessionId === 'string' && body.sessionId.trim()) {
    return { kind: 'session', sessionId: body.sessionId.trim() };
  }
  const cwd = expandHomePath(String(body?.cwd ?? body?.workspacePath ?? ''));
  const agentPreset = typeof body?.agentPreset === 'string' && body.agentPreset.trim() ? body.agentPreset.trim() : undefined;
  if (cwd || agentPreset) {
    return {
      kind: 'new_once',
      create: {
        ...(cwd ? { cwd } : {}),
        ...(agentPreset ? { agentPreset } : {}),
      },
    };
  }
  return { kind: 'new_once' };
}

export function buildWorkspacesListData({ wsSnap = null, rawSessions = [], ephemeralSessions = null } = {}) {
  const safeSnap = wsSnap ?? { workspaces: [], archivedSessionIds: [], pinnedSessionIds: [] };
  const explicit = (safeSnap.workspaces ?? []).filter(
    (w) => !isEphemeralScratchPath(w?.rootPath ?? w?.path ?? ''),
  );
  const visibleSessions = ephemeralSessions ? ephemeralSessions.filterRawSessions(rawSessions) : rawSessions;
  // Deduplicate `safeRealpath` calls per unique path so 50 sessions sharing `/root/workspace`
  // trigger ONE `realpathSync` instead of 50 redundant container syscalls during `/bootstrap`!
  const realpathMemo = new Map();
  const cachedSafeRealpath = (p) => {
    if (typeof p !== 'string' || !p) return '';
    let hit = realpathMemo.get(p);
    if (hit === undefined) {
      hit = safeRealpath(p);
      realpathMemo.set(p, hit);
    }
    return hit;
  };
  const seenPaths = new Set(
    explicit
      .map((w) => cachedSafeRealpath(w.rootPath ?? w.path))
      .filter(Boolean),
  );

  const derived = [];
  if (Array.isArray(visibleSessions) && visibleSessions.length > 0) {
    const byCwd = new Map();
    for (const s of visibleSessions) {
      const cwd = s?.cwd ?? s?.projections?.values?.workingDirectory;
      if (typeof cwd !== 'string' || !cwd.trim() || isEphemeralScratchPath(cwd)) continue;
      const canon = cachedSafeRealpath(cwd);
      if (seenPaths.has(canon)) continue;
      const ts = Number(s?.updatedAt ?? 0);
      const sid = s?.sessionId ?? s?.id ?? null;
      const cur = byCwd.get(canon);
      if (!cur) {
        byCwd.set(canon, {
          id: cwd,
          name: basename(cwd) || cwd,
          title: basename(cwd) || cwd,
          path: cwd,
          rootPath: cwd,
          sessionIds: sid ? [sid] : [],
          sessionCount: 1,
          latestSessionId: sid,
          lastUsedAt: ts,
          explicit: false,
          source: 'sessions',
        });
      } else {
        cur.sessionCount += 1;
        if (sid) cur.sessionIds.push(sid);
        if (ts > cur.lastUsedAt) {
          cur.lastUsedAt = ts;
          if (sid) cur.latestSessionId = sid;
        }
      }
    }
    derived.push(...[...byCwd.values()].sort((a, b) => b.lastUsedAt - a.lastUsedAt));
  }

  const workspaces = [...explicit, ...derived];
  if (workspaces.length === 0) {
    const envDefault = process.env.GBRIDGE_DEFAULT_WORKSPACE?.trim();
    const home = homedir();
    const androidWs = join(home, 'workspace');
    const defaultPath = envDefault || (existsSync(androidWs) ? androidWs : home);
    workspaces.push({
      id: defaultPath,
      name: basename(defaultPath) || 'workspace',
      title: basename(defaultPath) || 'workspace',
      path: defaultPath,
      rootPath: defaultPath,
      sessionIds: [],
      sessionCount: 0,
      explicit: false,
      source: 'default-home',
    });
  }
  return {
    workspaces,
    archivedSessionIds: ephemeralSessions
      ? ephemeralSessions.filterSessionIdList(safeSnap.archivedSessionIds ?? [])
      : (safeSnap.archivedSessionIds ?? []),
    pinnedSessionIds: ephemeralSessions
      ? ephemeralSessions.filterSessionIdList(safeSnap.pinnedSessionIds ?? [])
      : (safeSnap.pinnedSessionIds ?? []),
  };
}

export function registerWorkspaceDomain(router, { ctx, gateway, hub = null, ephemeralSessions = null, phoneState = null, isLocalAndroid = false }) {
  const MAX_TRACKED_ENTRIES = 512;
  const terminalSessionMap = new Map();
  const jobSessionMap = new Map();
  const trackBounded = (map, key, val) => {
    if (!key) return;
    if (map.has(key)) map.delete(key);
    map.set(key, val);
    while (map.size > MAX_TRACKED_ENTRIES) {
      const oldest = map.keys().next().value;
      if (oldest === undefined) break;
      map.delete(oldest);
    }
  };

  ephemeralSessions?.addSessionCleanupHook?.(async (targetSids, { peer } = {}) => {
    for (const [termId, ownerSid] of [...terminalSessionMap.entries()]) {
      if (targetSids.has(ownerSid)) {
        terminalSessionMap.delete(termId);
        if (gateway?.has?.('terminal/close')) {
          await gateway.call('terminal/close', { agentId: ownerSid, id: termId }, { peer }).catch(() => {});
        }
      }
    }
    for (const [jobId, ownerSid] of [...jobSessionMap.entries()]) {
      if (targetSids.has(ownerSid)) {
        jobSessionMap.delete(jobId);
        if (gateway?.has?.('job/kill')) {
          await gateway.call('job/kill', { request: { sessionId: ownerSid, jobId } }, { peer }).catch(() => {});
        }
      }
    }
  });

  // ---------------- Workspaces & Files ----------------
  router.get('/workspaces', async (_req, res, { peer }) => {
    const [wsSnap, rawSessionsResp] = await Promise.all([
      readWorkspaceRegistrySnapshot(ctx, gateway, peer),
      gateway.has('session/list')
        ? gateway.call('session/list', {}, { peer }).catch(() => null)
        : null,
    ]);
    const rawSessions = Array.isArray(rawSessionsResp)
      ? rawSessionsResp
      : (Array.isArray(rawSessionsResp?.items)
          ? rawSessionsResp.items
          : (Array.isArray(rawSessionsResp?.sessions) ? rawSessionsResp.sessions : []));
    const data = buildWorkspacesListData({ wsSnap, rawSessions, ephemeralSessions });
    sendJson(res, 200, { v: 1, ...data });
  }, { domain: 'files' });

  router.post('/workspaces', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const reqPath = expandHomePath(typeof body.path === 'string' ? body.path : '');
    const reqTitle = typeof body.title === 'string' && body.title.trim()
      ? body.title.trim()
      : (typeof body.name === 'string' && body.name.trim() ? body.name.trim() : undefined);
    const created = await gateway.call('workspace/create', {
      ...body,
      ...(reqPath ? { path: reqPath } : {}),
      ...(reqTitle ? { title: reqTitle } : {}),
    }, { peer });
    let norm = normalizeExplicitWorkspace(created?.workspace ?? created);
    // DSH workspace/create ignores custom `title`; immediately rename when a custom title was requested.
    if (norm?.workspaceId && reqTitle && norm.title !== reqTitle && gateway.has('workspace/rename')) {
      try {
        await gateway.call('workspace/rename', { workspaceId: norm.workspaceId, title: reqTitle }, { peer });
        norm = { ...norm, title: reqTitle, name: reqTitle };
      } catch (err) {
        logSuppressed(ctx?.logger, 'workspace', err, { detail: `workspace/rename failed for ${norm.workspaceId}` });
      }
    }

    // Optionally attach matching ungrouped sessions so they immediately appear grouped in Official WebUI!
    let attachedCount = 0;
    const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
    if (norm?.workspaceId && body.attachMatchingSessions !== false && reg && typeof reg.get === 'function' && gateway.has('session/list')) {
      const entity = reg.get(norm.workspaceId);
      if (entity && typeof entity.attachSession === 'function') {
        const rawSessions = await gateway.call('session/list', {}, { peer }).catch(() => null);
        const rawList = Array.isArray(rawSessions) ? rawSessions : (rawSessions?.items ?? rawSessions?.sessions ?? []);
        const sessions = ephemeralSessions ? ephemeralSessions.filterRawSessions(rawList) : rawList;
        const targetPath = safeRealpath(norm.path);
        for (const s of sessions) {
          const sid = s?.sessionId ?? s?.id;
          const scwd = s?.cwd ?? s?.projections?.values?.workingDirectory;
          if (!sid || !scwd) continue;
          if (safeRealpath(scwd) === targetPath) {
            try {
              await entity.attachSession(String(sid));
              attachedCount += 1;
            } catch (err) {
              logSuppressed(ctx?.logger, 'workspace', err, { level: 'debug', detail: `attachSession(${sid}) failed` });
            }
          }
        }
      }
    }
    sendJson(res, 201, { v: 1, workspace: norm ?? created, attachedCount });
  }, { domain: 'files' });

  router.post('/workspaces/organize-by-cwd', async (_req, res, { peer }) => {
    const rawSessions = gateway.has('session/list')
      ? await gateway.call('session/list', {}, { peer }).catch(() => [])
      : [];
    const rawList = Array.isArray(rawSessions) ? rawSessions : (rawSessions?.items ?? rawSessions?.sessions ?? []);
    const sessions = (ephemeralSessions ? ephemeralSessions.filterRawSessions(rawList) : rawList)
      .filter((s) => !isEphemeralScratchPath(s?.cwd ?? s?.projections?.values?.workingDirectory ?? ''));
    const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
    const createdWorkspaces = [];
    let attachedCount = 0;

    const byDir = new Map();
    for (const s of sessions) {
      const sid = s?.sessionId ?? s?.id;
      const scwd = s?.cwd ?? s?.projections?.values?.workingDirectory;
      if (!sid || typeof scwd !== 'string' || !scwd.trim()) continue;
      const canon = safeRealpath(scwd);
      if (!byDir.has(canon)) byDir.set(canon, { path: scwd, sids: [] });
      byDir.get(canon).sids.push(String(sid));
    }

    for (const [canon, info] of byDir.entries()) {
      const ws = await ensureExplicitWorkspaceForPath(ctx, gateway, canon, { peer });
      if (!ws?.workspaceId) continue;
      createdWorkspaces.push(ws);
      const entity = reg?.get?.(ws.workspaceId);
      if (entity && typeof entity.attachSession === 'function') {
        for (const sid of info.sids) {
          try {
            await entity.attachSession(sid);
            attachedCount += 1;
          } catch (err) {
            logSuppressed(ctx?.logger, 'workspace', err, { level: 'debug', detail: `organize attachSession(${sid}) failed` });
          }
        }
      }
    }
    sendJson(res, 200, {
      v: 1,
      workspacesCount: createdWorkspaces.length,
      attachedCount,
    });
  }, { domain: 'files' });

  router.post('/workspaces/:id/attach-session', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const sessionId = String(body.sessionId || '');
    if (!sessionId) throw new GbridgeError(400, 'gbridge/validation_error', 'sessionId is required');
    const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
    const entity = reg?.get?.(params.id);
    if (entity && typeof entity.attachSession === 'function') {
      await entity.attachSession(sessionId);
      sendJson(res, 200, { v: 1, workspaceId: params.id, sessionId, attached: true });
      return;
    }
    throw new GbridgeError(404, 'workspace/not_found', `workspace "${params.id}" not found`);
  }, { domain: 'files' });

  router.patch('/workspaces/:id', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const results = {};
    const nextTitle = typeof body.title === 'string' ? body.title : (typeof body.name === 'string' ? body.name : null);
    if (nextTitle !== null) {
      results.rename = await gateway.call('workspace/rename', {
        workspaceId: params.id,
        title: nextTitle,
      }, { peer });
    }
    const beforeWs = body.beforeWorkspaceId !== undefined ? body.beforeWorkspaceId : body.beforeId;
    if (typeof beforeWs === 'string' || beforeWs === null) {
      results.reorder = await gateway.call('workspace/insertBefore', {
        workspaceId: params.id,
        ...(beforeWs ? { beforeWorkspaceId: beforeWs } : {}),
      }, { peer });
    }
    sendJson(res, 200, { v: 1, results });
  }, { domain: 'files' });

  router.delete('/workspaces/:id', async (_req, res, { params, peer }) => {
    const result = await gateway.call('workspace/delete', { workspaceId: params.id }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'files' });

  async function assertAllowedBrowsePath(targetPath, peer) {
    const realTarget = safeRealpath(targetPath || homedir());
    if (!realTarget) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'directory path could not be resolved');
    }
    const allowedRoots = [];
    const homeReal = safeRealpath(homedir());
    if (homeReal) allowedRoots.push(homeReal);
    if (isLocalAndroid) {
      for (const androidRoot of ['/sdcard', '/storage/emulated/0']) {
        if (existsSync(androidRoot)) {
          const r = safeRealpath(androidRoot);
          if (r) allowedRoots.push(r);
        }
      }
    }
    const snap = await readWorkspaceRegistrySnapshot(ctx, gateway, peer).catch(() => ({ workspaces: [] }));
    for (const w of snap.workspaces) {
      const wReal = safeRealpath(w.path);
      if (wReal) allowedRoots.push(wReal);
    }
    const isAllowed = allowedRoots.some((root) => realTarget === root || realTarget.startsWith(root + sep));
    if (!isAllowed) {
      throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'requested directory is outside allowed roots');
    }
    return realTarget;
  }

  router.get('/fs/browse', async (_req, res, { searchParams, peer }) => {
    const rawPath = searchParams.get('path') || undefined;
    const expandedPath = rawPath ? expandHomePath(rawPath) : homedir();
    const safePath = await assertAllowedBrowsePath(expandedPath, peer);
    if (gateway.has('directoryPicker/list')) {
      try {
        const resData = await gateway.call('directoryPicker/list', { path: safePath }, { peer });
        if (Array.isArray(resData)) {
          const curDir = safePath;
          const parent = dirname(curDir);
          sendJson(res, 200, {
            v: 1,
            path: curDir,
            parent: parent === curDir ? null : parent,
            home: homedir(),
            entries: resData,
          });
          return;
        }
        if (resData && typeof resData === 'object') {
          const curDir = String(resData.path || safePath);
          const parent = resData.parent !== undefined ? resData.parent : (dirname(curDir) === curDir ? null : dirname(curDir));
          const list = Array.isArray(resData.entries)
            ? resData.entries
            : (Array.isArray(resData.items) ? resData.items : []);
          sendJson(res, 200, {
            v: 1,
            path: curDir,
            parent,
            home: homedir(),
            entries: list,
          });
          return;
        }
      } catch (err) {
        if (err?.details?.upstreamCode !== 'directory-picker/unavailable') {
          // Fall back gracefully to direct filesystem browse when upstream fails
        }
      }
    }
    sendJson(res, 200, { v: 1, ...fallbackBrowseDir(safePath) });
  }, { domain: 'files' });

  router.post('/fs/mkdir', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const basePath = expandHomePath(String(body.path || homedir()));
    const safeBasePath = await assertAllowedBrowsePath(basePath, peer);
    const childName = typeof body.name === 'string' ? body.name.trim() : '';
    if (childName && (childName.includes('/') || childName.includes('\\') || childName === '..' || childName === '.')) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'directory name cannot contain path separators or traversal segments');
    }
    const fullTarget = childName
      ? assertContainedWorkspacePath(safeBasePath, childName).fullPath
      : safeBasePath;
    if (gateway.has('directoryPicker/createDirectory')) {
      try {
        const result = await gateway.call('directoryPicker/createDirectory', {
          ...body,
          path: safeBasePath,
          ...(childName ? { name: childName } : {}),
        }, { peer });
        sendJson(res, 201, { v: 1, path: fullTarget, result });
        return;
      } catch (err) {
        logSuppressed(ctx?.logger, 'workspace', err, { detail: `directoryPicker/createDirectory failed for ${fullTarget}, falling back to mkdirSync` });
      }
    }
    mkdirSync(fullTarget, { recursive: true });
    sendJson(res, 201, { v: 1, path: fullTarget, created: true });
  }, { domain: 'files' });

  async function resolveWorkspaceScope(idParam, querySessionId, peer) {
    if (ephemeralSessions) {
      const ephemRec =
        ephemeralSessions.resolveActiveSessionRecord?.(idParam) ||
        (querySessionId ? ephemeralSessions.resolveActiveSessionRecord?.(querySessionId) : null);
      if (ephemRec) {
        return { sid: ephemRec.sessionId, dirPath: ephemRec.workDir };
      }
    }
    let sid = querySessionId || null;
    const requestedPath = idParam.startsWith('/') || idParam.startsWith('~') ? expandHomePath(idParam) : null;
    const requestedReal = requestedPath ? safeRealpath(requestedPath) : null;
    let dirPath = null;
    const snap = await readWorkspaceRegistrySnapshot(ctx, gateway, peer).catch(() => ({ workspaces: [] }));
    // Prioritize explicit workspace ID or explicit filesystem path over ambient querySessionId
    // so browsing Workspace B while Session A is active never resolves back to Workspace A!
    const matched =
      snap.workspaces.find((w) => w.id === idParam || w.workspaceId === idParam) ||
      (requestedReal ? snap.workspaces.find((w) => safeRealpath(w.path) === requestedReal) : null) ||
      (!requestedReal && sid ? snap.workspaces.find((w) => Array.isArray(w.sessionIds) && w.sessionIds.includes(sid)) : null) ||
      snap.workspaces.find((w) => Array.isArray(w.sessionIds) && w.sessionIds.includes(idParam));
    if (matched) {
      if (matched.path) dirPath = matched.path;
      const wsSessions = Array.isArray(matched.sessionIds) ? matched.sessionIds : [];
      if (sid && !wsSessions.includes(sid)) {
        // querySessionId belongs to a different workspace — bind to a session inside `matched` instead.
        sid = wsSessions.length > 0 ? wsSessions[wsSessions.length - 1] : null;
      } else if (!sid && wsSessions.length > 0) {
        sid = wsSessions.includes(idParam) ? idParam : wsSessions[wsSessions.length - 1];
      }
    } else if (requestedReal) {
      // Security confinement: only permit explicit path-based scope if inside a registered workspace or user's $HOME (never `/` root!).
      const homeReal = safeRealpath(homedir());
      const insideRegistered = snap.workspaces.some((w) => {
        const wReal = safeRealpath(w.path);
        return wReal && (requestedReal === wReal || requestedReal.startsWith(wReal + sep));
      });
      const insideHome = homeReal && (requestedReal === homeReal || requestedReal.startsWith(homeReal + sep));
      if (insideRegistered || insideHome) {
        dirPath = requestedReal;
      }
    }
    return { sid, dirPath };
  }

  router.get('/workspaces/:id/files/tree', async (_req, res, { params, searchParams, peer }) => {
    const rawRel = searchParams.get('path');
    const relPath = rawRel && rawRel.trim() ? rawRel.trim() : '.';
    const { sid, dirPath } = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
    // DSH 0.2.2-rc.5 `workspaceFileScopeId` ONLY resolves a SessionId (never `ws-...` WorkspaceId).
    const scopeId = sid || (!params.id.startsWith('/') && !params.id.startsWith('ws-') ? params.id : null);
    if (scopeId && gateway.has('workspaceFiles/list')) {
      try {
        const entries = await gateway.call('workspaceFiles/list', {
          workspaceFileScopeId: scopeId,
          workspaceId: params.id,
          path: relPath,
        }, { peer });
        sendJson(res, 200, { v: 1, entries });
        return;
      } catch (err) {
        if (!dirPath) throw err;
      }
    }
    if (!dirPath) {
      throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'requested workspace path is outside allowed roots');
    }
    const { realBase, fullPath: targetDir } = assertContainedWorkspacePath(dirPath, relPath);
    sendJson(res, 200, {
      v: 1,
      entries: fallbackBrowseDir(targetDir, { relativeTo: realBase, includeDotfiles: true }),
    });
  }, { domain: 'files' });

  router.get('/workspaces/:id/files/read', async (_req, res, { params, searchParams, peer }) => {
    const path = searchParams.get('path');
    if (!path) throw new GbridgeError(400, 'gbridge/validation_error', 'query param path is required');
    const binary = searchParams.get('binary') === 'true';
    const offset = parseIntClamped(searchParams.get('offset') ?? 1, 1, 1, 1000000);
    const limit = parseIntClamped(searchParams.get('limit') ?? 400, 400, 1, 5000);
    const { sid, dirPath } = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
    const scopeId = sid || (!params.id.startsWith('/') && !params.id.startsWith('ws-') ? params.id : null);
    const ep = binary && gateway.has('workspaceFiles/readBytes') ? 'workspaceFiles/readBytes' : 'workspaceFiles/read';
    if (scopeId && gateway.has(ep)) {
      try {
        const rpcArgs = ep === 'workspaceFiles/readBytes'
          ? {
              workspaceFileScopeId: scopeId,
              workspaceId: params.id,
              path,
              options: {},
            }
          : {
              workspaceFileScopeId: scopeId,
              workspaceId: params.id,
              path,
              range: { offset, limit },
            };
        const data = await gateway.call(ep, rpcArgs, { peer });
        const rawBytes = (Buffer.isBuffer(data) || data instanceof Uint8Array)
          ? data
          : ((Buffer.isBuffer(data?.data) || data?.data instanceof Uint8Array) ? data.data : null);
        if (binary && rawBytes) {
          sendBinary(res, 200, rawBytes, data?.mimeType || 'application/octet-stream');
          return;
        }
        sendJson(res, 200, { v: 1, file: data });
        return;
      } catch (err) {
        if (!dirPath) throw err;
      }
    }
    if (!dirPath) {
      throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'requested workspace path is outside allowed roots');
    }
    const { realBase, fullPath } = assertContainedWorkspacePath(dirPath, path);
    let st;
    try {
      st = await stat(fullPath);
    } catch (err) {
      if (err?.code === 'ENOENT') {
        throw new GbridgeError(404, 'gbridge/file_not_found', 'requested file does not exist');
      }
      if (err?.code === 'EACCES' || err?.code === 'EPERM') {
        throw new GbridgeError(403, 'gbridge/file_access_denied', 'permission denied reading file');
      }
      throw err;
    }
    if (!st.isFile()) {
      throw new GbridgeError(400, 'gbridge/not_a_regular_file', 'requested path is not a regular file');
    }
    if (binary) {
      if (st.size > 16 * 1024 * 1024) {
        throw new GbridgeError(413, 'gbridge/file_too_large', 'binary file exceeds 16MB preview cap');
      }
      sendBinary(res, 200, await readFile(fullPath));
      return;
    }
    const relPathClean = relative(realBase, fullPath).replace(/\\/g, '/');
    if (st.size > 2 * 1024 * 1024) {
      if (st.size > 64 * 1024 * 1024) {
        throw new GbridgeError(413, 'gbridge/file_too_large', 'file exceeds 64MB streamed preview cap');
      }
      // Probe first 4KB for binary / UTF-16 BOM before streaming line window!
      const probeBuf = await new Promise((resolveProbe, rejectProbe) => {
        const chunks = [];
        let got = 0;
        const rs = createReadStream(fullPath, { start: 0, end: Math.min(4095, st.size - 1) });
        rs.on('data', (c) => { chunks.push(c); got += c.length; });
        rs.on('error', rejectProbe);
        rs.on('end', () => resolveProbe(Buffer.concat(chunks, got)));
      });
      const isUtf16Le = probeBuf.length >= 2 && probeBuf[0] === 0xff && probeBuf[1] === 0xfe;
      const isUtf16Be = probeBuf.length >= 2 && probeBuf[0] === 0xfe && probeBuf[1] === 0xff;
      if (!isUtf16Le && !isUtf16Be && probeBuf.includes(0)) {
        sendJson(res, 200, {
          v: 1,
          file: {
            path: relPathClean,
            binary: true,
            bytes: st.size,
            text: '',
            lines: 0,
            totalLines: 0,
            offset,
            limit,
            eof: true,
          },
        });
        return;
      }
      // Stream ONLY the requested `[offset, offset + limit)` line window for large UTF-8 logs/text!
      const slice = [];
      let lineNo = 0;
      let hasMoreAfter = false;
      const rs = isUtf16Be
        ? createReadStream(fullPath, { start: 2 })
        : createReadStream(fullPath, { encoding: isUtf16Le ? 'utf16le' : 'utf8' });
      let lineStream = rs;
      if (isUtf16Be) {
        let carry = null;
        const swapper = new Transform({
          transform(chunk, _enc, cb) {
            const buf = carry ? Buffer.concat([carry, chunk]) : Buffer.from(chunk);
            const evenLen = buf.length & ~1;
            carry = evenLen < buf.length ? Buffer.from(buf.subarray(evenLen)) : null;
            if (evenLen > 0) {
              const body = buf.subarray(0, evenLen);
              body.swap16();
              this.push(body.toString('utf16le'));
            }
            cb();
          },
        });
        rs.pipe(swapper);
        lineStream = swapper;
      }
      const rl = createInterface({ input: lineStream, crlfDelay: Infinity });
      try {
        for await (const line of rl) {
          lineNo += 1;
          if (lineNo < offset) continue;
          if (slice.length < limit) {
            slice.push(lineNo === 1 ? line.replace(/^\uFEFF/, '') : line);
          } else {
            hasMoreAfter = true;
            break;
          }
        }
      } finally {
        rl.close();
        rs.destroy();
      }
      sendJson(res, 200, {
        v: 1,
        file: {
          path: relPathClean,
          bytes: st.size,
          text: slice.join('\n'),
          lines: slice.length,
          offset,
          limit,
          eof: !hasMoreAfter,
        },
      });
      return;
    }
    const rawBuf = await readFile(fullPath);
    const isUtf16Le = rawBuf.length >= 2 && rawBuf[0] === 0xff && rawBuf[1] === 0xfe;
    const isUtf16Be = rawBuf.length >= 2 && rawBuf[0] === 0xfe && rawBuf[1] === 0xff;
    const sample = rawBuf.subarray(0, Math.min(rawBuf.length, 8192));
    if (!isUtf16Le && !isUtf16Be && sample.includes(0)) {
      sendJson(res, 200, {
        v: 1,
        file: {
          path: relPathClean,
          binary: true,
          bytes: st.size,
          text: '',
          lines: 0,
          totalLines: 0,
          offset,
          limit,
          eof: true,
        },
      });
      return;
    }
    let decodedText;
    if (isUtf16Le) {
      decodedText = rawBuf.subarray(2).toString('utf16le');
    } else if (isUtf16Be) {
      const swapped = Buffer.from(rawBuf.subarray(2));
      swapped.swap16();
      decodedText = swapped.toString('utf16le');
    } else {
      decodedText = rawBuf.toString('utf8').replace(/^\uFEFF/, '');
    }
    const allLines = decodedText.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');
    const slice = allLines.slice(offset - 1, offset - 1 + limit);
    const eof = (offset - 1 + limit) >= allLines.length;
    sendJson(res, 200, {
      v: 1,
      file: {
        path: relPathClean,
        bytes: st.size,
        text: slice.join('\n'),
        lines: slice.length,
        totalLines: allLines.length,
        offset,
        limit,
        eof,
      },
    });
  }, { domain: 'files' });

  router.get('/workspaces/:id/files/archive/list', async (_req, res, { params, searchParams, peer }) => {
    const path = searchParams.get('path');
    if (!path) throw new GbridgeError(400, 'gbridge/validation_error', 'query param path is required');
    const maxEntries = parseIntClamped(searchParams.get('maxEntries') ?? 2000, 2000, 1, 5000);
    const { dirPath } = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
    if (!dirPath) {
      throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'requested workspace path is outside allowed roots');
    }
    const { realBase, fullPath } = assertContainedWorkspacePath(dirPath, path);
    let st;
    try {
      st = await stat(fullPath);
    } catch (err) {
      if (err?.code === 'ENOENT') throw new GbridgeError(404, 'gbridge/file_not_found', 'requested archive does not exist');
      throw err;
    }
    if (!st.isFile()) throw new GbridgeError(400, 'gbridge/not_a_regular_file', 'requested path is not a regular file');
    try {
      const { listArchiveFile } = await loadArchiveInspector();
      const archive = await listArchiveFile(fullPath, { maxEntries });
      sendJson(res, 200, {
        v: 1,
        path: relative(realBase, fullPath).replace(/\\/g, '/'),
        archive,
      });
    } catch (err) {
      const status = typeof err?.status === 'number' ? err.status : 422;
      throw new GbridgeError(status, 'gbridge/archive_inspect_failed', err?.message || 'failed to inspect archive');
    }
  }, { domain: 'files' });

  router.get('/workspaces/:id/files/archive/entry', async (_req, res, { params, searchParams, peer }) => {
    const path = searchParams.get('path');
    const entry = searchParams.get('entry');
    if (!path || !entry) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'query params path and entry are required');
    }
    const { dirPath } = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
    if (!dirPath) {
      throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'requested workspace path is outside allowed roots');
    }
    const { fullPath } = assertContainedWorkspacePath(dirPath, path);
    try {
      const { readArchiveEntry } = await loadArchiveInspector();
      const extracted = await readArchiveEntry(fullPath, entry, { maxBytes: 8 * 1024 * 1024 });
      sendBinary(res, 200, extracted.bytes, 'application/octet-stream');
    } catch (err) {
      const status = typeof err?.status === 'number' ? err.status : 422;
      throw new GbridgeError(status, 'gbridge/archive_extract_failed', err?.message || 'failed to extract archive entry');
    }
  }, { domain: 'files' });

  router.get('/workspaces/:id/files/changes', async (_req, res, { params, searchParams, peer }) => {
    const requestedScope = searchParams.get('scope');
    const validScope = ['uncommitted', 'unstaged', 'staged'].includes(requestedScope) ? requestedScope : 'uncommitted';
    const resolved = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
    const sid = resolved.sid;
    const dirPath = resolved.dirPath;

    if (sid && gateway.has('forgePanel/localDiff')) {
      try {
        const diff = await gateway.call('forgePanel/localDiff', {
          sessionId: sid,
          scope: { kind: validScope },
        }, { peer });
        if (diff && typeof diff === 'object' && Array.isArray(diff.files)) {
          const files = diff.files.map(normalizeDiffFile).filter(Boolean);
          sendJson(res, 200, { v: 1, changes: { ...diff, source: 'forge-local-diff', files } });
          return;
        }
      } catch (err) {
        logSuppressed(ctx?.logger, 'workspace', err, { level: 'debug', detail: `forgePanel/localDiff failed for ${sid}, falling back to git CLI` });
      }
    }

    if (dirPath && existsSync(dirPath)) {
      const gitDiff = await fallbackGitDiff(dirPath, validScope);
      sendJson(res, 200, { v: 1, changes: gitDiff });
      return;
    }

    if (sid && gateway.has('workspaceFiles/changes')) {
      const frame = await readFirstStreamFrame(gateway, 'workspaceFiles/changes', {
        workspaceFileScopeId: sid,
        workspaceId: params.id,
        path: '',
      }, peer).catch(() => null);
      sendJson(res, 200, { v: 1, changes: frame ?? { base: null, files: [] } });
      return;
    }
    sendJson(res, 200, { v: 1, changes: { base: null, files: [] } });
  }, { domain: 'files' });

  router.post('/workspaces/:id/files/office-preview', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req);
    const { sid } = await resolveWorkspaceScope(params.id, body.sessionId || searchParams.get('sessionId'), peer);
    const ep = gateway.has('officeKit/render') ? 'officeKit/render' : 'officeToPdf/render';
    const rawPriority = body.priority;
    const priority = rawPriority === 'background' ? 'background' : 'foreground';
    const result = await gateway.call(ep, {
      workspaceFileScopeId: sid || params.id,
      workspaceId: params.id,
      ...body,
      priority,
    }, { peer });
    const pdfBytes = (Buffer.isBuffer(result) || result instanceof Uint8Array)
      ? result
      : ((Buffer.isBuffer(result?.data) || result?.data instanceof Uint8Array) ? result.data : null);
    if (pdfBytes) {
      sendBinary(res, 200, pdfBytes, 'application/pdf');
      return;
    }
    sendJson(res, 200, { v: 1, preview: result });
  }, { domain: 'files' });

  // Helper to list currently live/in-memory agent session IDs without resuming cold historical sessions.
  const listLiveAgentIdsIfAvailable = () => {
    const agents = ctx?.get?.('agents');
    if (!agents || typeof agents !== 'object') return null;
    try {
      if (agents instanceof Map) {
        return [...agents.keys()].map(String).filter(Boolean);
      }
      if (typeof agents.listActiveIds === 'function') {
        const ids = agents.listActiveIds();
        if (Array.isArray(ids)) return ids.map(String).filter(Boolean);
      }
      if (typeof agents.list === 'function') {
        const list = agents.list();
        if (Array.isArray(list)) {
          return list
            .map((a) => String(a?.id ?? a?.sessionId ?? a?.agentId ?? ''))
            .filter(Boolean);
        }
      }
      for (const mapKey of ['active', 'agents', 'sessions', 'instances', 'live']) {
        const m = agents[mapKey];
        if (m instanceof Map) {
          return [...m.keys()].map(String).filter(Boolean);
        }
      }
    } catch {
      return null;
    }
    return null;
  };

  // ---------------- Terminal ----------------
  router.get('/terminals', async (_req, res, { searchParams, peer }) => {
    const explicitSid = searchParams.get('sessionId') || searchParams.get('agentId');
    if (explicitSid) {
      const list = await gateway.call('terminal/list', { sessionId: explicitSid }, { peer }).catch(() => []);
      const terminals = (Array.isArray(list) ? list : []).map((t) => {
        if (t?.id) trackBounded(terminalSessionMap, String(t.id), explicitSid);
        return { ...t, sessionId: explicitSid };
      });
      sendJson(res, 200, { v: 1, terminals });
      return;
    }
    const liveIds = listLiveAgentIdsIfAvailable();
    const visibleLiveIds = liveIds !== null && ephemeralSessions
      ? ephemeralSessions.filterSessionIdList(liveIds)
      : liveIds;
    const targetSids = visibleLiveIds !== null
      ? visibleLiveIds.slice(0, 6)
      : await listRecentSessionIds(gateway, peer, 6, ephemeralSessions);
    if (targetSids.length === 0) {
      sendJson(res, 200, { v: 1, terminals: [] });
      return;
    }
    const settled = await Promise.allSettled(
      targetSids.map(async (sid) => {
        const list = await gateway.call('terminal/list', { sessionId: sid }, { peer });
        return (Array.isArray(list) ? list : []).map((t) => {
          if (t?.id) trackBounded(terminalSessionMap, String(t.id), sid);
          return { ...t, sessionId: sid };
        });
      }),
    );
    const merged = [];
    const seen = new Set();
    for (const r of settled) {
      if (r.status !== 'fulfilled') continue;
      for (const item of r.value) {
        const key = String(item?.id ?? '');
        if (!key || seen.has(key)) continue;
        seen.add(key);
        merged.push(item);
      }
    }
    sendJson(res, 200, { v: 1, terminals: merged });
  }, { domain: 'terminal' });

  router.get('/terminals/shells', async (_req, res, { searchParams, peer }) => {
    let agentId = searchParams.get('agentId') || searchParams.get('sessionId') || undefined;
    if (!agentId) {
      const recent = await listRecentSessionIds(gateway, peer, 1, ephemeralSessions);
      agentId = recent[0];
    }
    if (agentId) {
      try {
        const shells = await gateway.call('terminal/shells', { agentId }, { peer });
        sendJson(res, 200, { v: 1, shells });
        return;
      } catch (err) {
        logSuppressed(ctx?.logger, 'workspace', err, { level: 'debug', detail: 'terminal/shells RPC failed, falling back to local shell probe' });
      }
    }
    const candidates = [process.env.SHELL, '/bin/zsh', '/bin/bash', '/bin/sh'].filter(Boolean);
    const unique = [...new Set(candidates)].filter((p) => existsSync(p));
    const fallbackShells = unique.map((p, idx) => ({
      path: p,
      name: basename(p),
      isDefault: idx === 0,
    }));
    sendJson(res, 200, { v: 1, shells: fallbackShells });
  }, { domain: 'terminal' });

  router.post('/terminals', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    let agentId = body.agentId ?? body.sessionId;
    if (!agentId) {
      const recent = await listRecentSessionIds(gateway, peer, 1, ephemeralSessions);
      agentId = recent[0];
    }
    if (!agentId) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'sessionId is required to create a terminal when no session exists');
    }
    const termReq = {
      id: body.id || randomUUID(),
      cols: parseIntClamped(body.cols ?? 80, 80, 10, 500),
      rows: parseIntClamped(body.rows ?? 24, 24, 4, 200),
      ...(body.shellPath || body.shell ? { shellPath: body.shellPath ?? body.shell } : {}),
    };
    const terminal = await gateway.call('terminal/create', {
      agentId,
      request: body.request ?? termReq,
    }, { peer });
    const termId = String(terminal?.id ?? termReq.id);
    trackBounded(terminalSessionMap, termId, String(agentId));
    sendJson(res, 201, {
      v: 1,
      terminal: {
        ...(terminal && typeof terminal === 'object' ? terminal : { id: termId }),
        sessionId: String(agentId),
      },
    });
  }, { domain: 'terminal' });

  const resolveTerminalOwningAgentId = async (termId, explicitAgentId, peer) => {
    if (explicitAgentId) return String(explicitAgentId);
    const cached = terminalSessionMap.get(termId);
    if (cached) return cached;
    const recent = await listRecentSessionIds(gateway, peer, 8, ephemeralSessions);
    if (gateway.has('terminal/list') && recent.length > 0) {
      for (const sid of recent) {
        const listed = await gateway.call('terminal/list', { agentId: sid }, { peer }).catch(() => null);
        const arr = Array.isArray(listed) ? listed : (Array.isArray(listed?.terminals) ? listed.terminals : []);
        if (arr.some((t) => String(t?.id ?? t?.terminalId ?? '') === String(termId))) {
          trackBounded(terminalSessionMap, String(termId), String(sid));
          return String(sid);
        }
      }
    }
    return recent[0];
  };

  router.patch('/terminals/:id', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const agentId = await resolveTerminalOwningAgentId(
      params.id,
      body.agentId ?? body.sessionId,
      peer,
    );
    const results = {};
    if (typeof body.title === 'string') {
      results.rename = await gateway.call('terminal/rename', {
        ...(agentId ? { agentId } : {}),
        id: params.id,
        title: body.title,
      }, { peer });
    }
    if (
      typeof body.cols === 'number' &&
      typeof body.rows === 'number' &&
      Number.isFinite(body.cols) &&
      Number.isFinite(body.rows)
    ) {
      const cols = Math.max(10, Math.min(500, Math.round(body.cols)));
      const rows = Math.max(4, Math.min(200, Math.round(body.rows)));
      if (typeof hub?.sendTerminalResize === 'function' && hub.sendTerminalResize(params.id, cols, rows)) {
        results.resize = { ok: true, via: 'uplink', cols, rows };
      } else if (gateway.has('terminal/resize')) {
        results.resize = await gateway.call('terminal/resize', {
          ...(agentId ? { agentId } : {}),
          id: params.id,
          terminalId: params.id,
          cols,
          rows,
        }, { peer });
      }
    }
    // Note: in DSH 0.2.2-rc.5 `terminal/retain` is a stream endpoint (`mode: 'stream'`) managed via
    // WS terminal channel subscriptions; never invoke it as unary RPC.
    sendJson(res, 200, { v: 1, results });
  }, { domain: 'terminal' });

  router.delete('/terminals/:id', async (_req, res, { params, searchParams, peer }) => {
    const agentId = await resolveTerminalOwningAgentId(
      params.id,
      searchParams.get('agentId') || searchParams.get('sessionId'),
      peer,
    );
    const result = await gateway.call('terminal/close', {
      ...(agentId ? { agentId } : {}),
      id: params.id,
    }, { peer });
    terminalSessionMap.delete(params.id);
    sendJson(res, 200, { v: 1, closed: true, result });
  }, { domain: 'terminal' });

  // ---------------- Subagents, Teams, Trajectory & Jobs ----------------
  router.get('/sessions/:id/projections', async (_req, res, { params, peer }) => {
    const projections = await gateway.call('session/projections', { sessionId: params.id }, { peer });
    sendJson(res, 200, { v: 1, sessionId: params.id, projections });
  }, { domain: 'subagents' });

  router.post('/subagents/:id/prompt', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req, Math.max(DEFAULT_MAX_UPLOAD_BYTES, 16 * 1024 * 1024));
    const src = body.request && typeof body.request === 'object' ? body.request : body;
    const allowedImageMimes = new Set(['image/png', 'image/jpeg', 'image/webp', 'image/gif']);
    const rawParts = Array.isArray(src.content)
      ? src.content
      : [{ type: 'text', text: String(src.text ?? body.text ?? '') }];
    const content = [];
    for (const p of rawParts) {
      if (!p || typeof p !== 'object') continue;
      if (p.type === 'text' && typeof p.text === 'string') {
        content.push({ type: 'text', text: p.text });
      } else if (p.type === 'image') {
        let mt = String(p.mediaType || p.mimeType || '').toLowerCase();
        if (mt === 'image/jpg') mt = 'image/jpeg';
        if (allowedImageMimes.has(mt) && typeof p.data === 'string' && p.data) {
          content.push({
            type: 'image',
            mediaType: mt,
            data: p.data,
            ...(typeof p.name === 'string' && p.name ? { name: p.name } : {}),
          });
        }
      }
    }
    // DSH 0.2.2-rc.5 `subagents/prompt` strictCodec allows ONLY:
    // `{ requestId, childSessionId, delivery, content, clientTimeZone? }` (NO `mode` or `parentSessionId`).
    const requestObj = {
      requestId: String(src.requestId || body.requestId || randomUUID()),
      childSessionId: params.id,
      delivery: src.delivery === 'queue' ? 'queue' : 'steer',
      content: content.length > 0 ? content : [{ type: 'text', text: '' }],
      ...(typeof (src.clientTimeZone ?? body.clientTimeZone) === 'string' && (src.clientTimeZone ?? body.clientTimeZone)
        ? { clientTimeZone: String(src.clientTimeZone ?? body.clientTimeZone) }
        : {}),
    };
    const result = await gateway.call('subagents/prompt', { request: requestObj }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'subagents' });

  router.post('/subagents/:id/interrupt', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    let result;
    if (gateway.has('subagents/interruptByUser')) {
      result = await gateway.call('subagents/interruptByUser', {
        childSessionId: params.id,
      }, { peer });
    } else if (body.parentSessionId && gateway.has('subagents/interruptByParent')) {
      result = await gateway.call('subagents/interruptByParent', {
        childSessionId: params.id,
        parentSessionId: String(body.parentSessionId),
        mode: body.mode || 'continuable',
      }, { peer }).catch(async () => {
        if (gateway.has('session/cancel')) {
          return gateway.call('session/cancel', { sessionId: params.id }, { peer });
        }
        throw new GbridgeError(501, 'gbridge/endpoint_unsupported', 'subagent interrupt failed');
      });
    } else if (gateway.has('session/cancel')) {
      result = await gateway.call('session/cancel', { sessionId: params.id }, { peer });
    } else {
      throw new GbridgeError(501, 'gbridge/endpoint_unsupported', 'host DSH does not expose subagent interrupt');
    }
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'subagents' });

  router.get('/jobs', async (_req, res, { searchParams, peer }) => {
    const explicitSid = searchParams.get('sessionId') || undefined;
    if (!gateway.has('job/list')) {
      sendJson(res, 200, { v: 1, jobs: [] });
      return;
    }
    if (!explicitSid) {
      // Fast-path: check direct `ctx.jobs` service or live in-memory agents so cold-start Stage 2
      // NEVER wakes up to 8 dormant historical sessions just to discover 0 running jobs!
      const jobsSvc = ctx?.get?.('jobs');
      if (jobsSvc && typeof jobsSvc.list === 'function') {
        try {
          const direct = await Promise.resolve(jobsSvc.list());
          if (Array.isArray(direct)) {
            sendJson(res, 200, { v: 1, jobs: direct });
            return;
          }
        } catch {
          // Fall through to agent/RPC path.
        }
      }
    }
    const liveIds = !explicitSid ? listLiveAgentIdsIfAvailable() : null;
    const sids = explicitSid
      ? [explicitSid]
      : ((liveIds !== null && ephemeralSessions ? ephemeralSessions.filterSessionIdList(liveIds) : liveIds) !== null
          ? (ephemeralSessions ? ephemeralSessions.filterSessionIdList(liveIds) : liveIds).slice(0, 8)
          : await listRecentSessionIds(gateway, peer, 8, ephemeralSessions));
    if (sids.length === 0) {
      sendJson(res, 200, { v: 1, jobs: [] });
      return;
    }
    const settled = await Promise.allSettled(
      sids.map(async (sid) => {
        const frame = await readFirstStreamFrame(gateway, 'job/list', { request: { sessionId: sid } }, peer, 1200);
        const list = Array.isArray(frame?.jobs)
          ? frame.jobs
          : (Array.isArray(frame?.items) ? frame.items : (Array.isArray(frame) ? frame : []));
        return list.map((j) => {
          const jid = String(j?.id ?? j?.jobId ?? '');
          if (jid) trackBounded(jobSessionMap, jid, sid);
          return { ...(j && typeof j === 'object' ? j : {}), sessionId: j?.sessionId ?? sid };
        });
      }),
    );
    const jobs = [];
    const seen = new Set();
    for (const r of settled) {
      if (r.status !== 'fulfilled') continue;
      for (const j of r.value) {
        const key = String(j?.id ?? j?.jobId ?? '');
        if (key && seen.has(key)) continue;
        if (key) seen.add(key);
        jobs.push(j);
      }
    }
    sendJson(res, 200, { v: 1, jobs });
  }, { domain: 'jobs' });

  router.post('/jobs/:id/kill', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req).catch(() => ({}));
    let sessionId = body?.sessionId || searchParams.get('sessionId') || jobSessionMap.get(params.id);
    if (!sessionId) {
      const recent = await listRecentSessionIds(gateway, peer, 1, ephemeralSessions);
      sessionId = recent[0];
    }
    const result = await gateway.call('job/kill', {
      request: {
        ...(sessionId ? { sessionId } : {}),
        jobId: params.id,
      },
    }, { peer });
    phoneState?.notifyJobState?.(params.id, 'killed', 'job_killed');
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'jobs' });

  // ---------------- Schedule (Automation) ----------------
  router.get('/schedules', async (_req, res, { peer }) => {
    const ep = gateway.has('schedule/catalog') ? 'schedule/catalog' : 'schedule/list';
    const raw = await gateway.call(ep, {}, { peer });
    const schedules = Array.isArray(raw)
      ? raw
      : (Array.isArray(raw?.items) ? raw.items : (Array.isArray(raw?.schedules) ? raw.schedules : []));
    sendJson(res, 200, { v: 1, schedules });
  }, { domain: 'schedule' });

  router.post('/schedules', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    let requestObj;
    if (body?.request && typeof body.request === 'object') {
      requestObj = body.request;
    } else {
      const title = String(body.title ?? body.name ?? '').trim();
      const prompt = String(body.prompt ?? body.command ?? '').trim();
      const timing = resolveScheduleTiming(body);
      if (!title) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule title is required');
      if (!prompt) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule prompt is required');
      if (!timing) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule timing or cronExpr is required');
      requestObj = {
        title: title.slice(0, 120),
        prompt,
        timing,
        target: resolveScheduleTarget(body),
      };
    }
    const created = await gateway.call('schedule/create', { request: requestObj }, { peer });
    sendJson(res, 201, { v: 1, schedule: created });
  }, { domain: 'schedule' });

  router.get('/schedules/:id/history', async (_req, res, { params, searchParams, peer }) => {
    const limit = parseIntClamped(searchParams.get('limit') ?? 20, 20, 1, 100);
    const before = searchParams.get('before') || undefined;
    const history = await gateway.call('schedule/history', {
      request: {
        id: params.id,
        limit,
        ...(before ? { before } : {}),
      },
    }, { peer });
    sendJson(res, 200, { v: 1, history });
  }, { domain: 'schedule' });

  router.patch('/schedules/:id', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const ep = gateway.has('schedule/edit') ? 'schedule/edit' : 'schedule/update';
    if (ep === 'schedule/edit') {
      let requestObj;
      if (body?.request && typeof body.request === 'object') {
        requestObj = { id: params.id, ...body.request };
      } else if (body?.action === 'delete') {
        requestObj = {
          id: params.id,
          action: 'delete',
          ...(body.expectedUpdatedAt ? { expectedUpdatedAt: body.expectedUpdatedAt } : {}),
        };
      } else {
        const patch = body?.patch && typeof body.patch === 'object' ? { ...body.patch } : {};
        if (typeof body.title === 'string' && body.title.trim()) patch.title = body.title.trim();
        else if (typeof body.name === 'string' && body.name.trim()) patch.title = body.name.trim();
        if (typeof body.prompt === 'string' && body.prompt.trim()) patch.prompt = body.prompt.trim();
        const timing = resolveScheduleTiming(body);
        if (timing) patch.timing = timing;
        if (body.target && typeof body.target === 'object') patch.target = body.target;
        if (typeof body.active === 'boolean') patch.active = body.active;
        else if (typeof body.enabled === 'boolean') patch.active = body.enabled;
        requestObj = {
          id: params.id,
          action: 'update',
          patch,
          ...(body.expectedUpdatedAt ? { expectedUpdatedAt: body.expectedUpdatedAt } : {}),
        };
      }
      const result = await gateway.call('schedule/edit', { request: requestObj }, { peer });
      sendJson(res, 200, { v: 1, result });
      return;
    }
    const result = await gateway.call(ep, { scheduleId: params.id, id: params.id, ...body }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'schedule' });

  router.delete('/schedules/:id', async (_req, res, { params, peer }) => {
    if (gateway.has('schedule/delete')) {
      const result = await gateway.call('schedule/delete', { scheduleId: params.id, id: params.id }, { peer });
      sendJson(res, 200, { v: 1, deleted: true, result });
      return;
    }
    const result = await gateway.call('schedule/edit', {
      request: { id: params.id, action: 'delete' },
    }, { peer });
    sendJson(res, 200, { v: 1, deleted: true, result });
  }, { domain: 'schedule' });

  router.post('/schedules/prune', async (_req, res, { peer }) => {
    const result = await gateway.call('schedule/deleteInactive', {}, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'schedule' });

  router.post('/schedules/:id/run', async (_req, res, { params, peer }) => {
    const result = await gateway.call('schedule/run', { request: { id: params.id } }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'schedule' });
}
