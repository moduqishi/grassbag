/**
 * Local Agent Preset Manager for `dsh-gbridge`.
 *
 * Bridges the gap between DSH 0.2.x's bundle-based preset architecture (`@deepseek-ai/dsh-agent-preset`
 * via `pluginManager/installBundle`) and mobile/desktop local preset workflows:
 * - Zero-dependency import of:
 *   1. DSH patch export `.zip` / `.tgz` (e.g. `preset-*.insert.yml` + `prompt-inject.md` + `default-preset-optional.yml`)
 *   2. Official DSH 0.2.x bundle `.zip` / `.tgz` (`package.json` `dsh.bundle.patch` + `cordis.patch.yml`)
 *   3. Legacy DSH 0.1.0 preset `.zip` (`preset.yml` + `agent.cordis.yml`)
 *   4. Single-file `.yml` / `.yaml`, `.json`, or `.md` / `.txt` persona prompt
 * - Preserves Cordis `!!js` YAML tags verbatim when importing or patching presets
 * - Materializes DSH 0.2.x bundles under `<dshHome>/grassbag-presets/<id>/` and registers via `pluginManager/installBundle`
 * - Enriches `GET /presets` and `GET /presets/:id` with source, editability, persona preview, plugin list, and pending-restart state
 * - Exports any preset (local, plugin, or built-in) as a portable `.zip` compatible with both GrassBag and Desktop DSH
 */

import { createHash, randomBytes } from 'node:crypto';
import { existsSync } from 'node:fs';
import { lstat, mkdir, mkdtemp, open, readdir, realpath, rename, rm, unlink, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { homedir, tmpdir } from 'node:os';
import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

import { ignoreCleanupError, logSuppressed } from './diagnostics.js';
import { writeSettingsPatch } from './gateway.js';
import { GbridgeError } from './http-util.js';
import {
  isPathWithinRoot,
  isStrictlyWithinRoot,
  OPEN_READ_NOFOLLOW_FLAGS,
  readFdBounded,
  writeFileAtomicSafe,
} from './safe-fs.js';

let _archiveInspectorPromise = null;
function loadArchiveInspector() {
  if (!_archiveInspectorPromise) {
    _archiveInspectorPromise = import('./archive-inspector.js').catch((err) => {
      _archiveInspectorPromise = null;
      throw err;
    });
  }
  return _archiveInspectorPromise;
}

let _deflateRawSync = null;
function getDeflateRawSync() {
  if (!_deflateRawSync) {
    _deflateRawSync = createRequire(import.meta.url)('node:zlib').deflateRawSync;
  }
  return _deflateRawSync;
}

const MAX_IMPORT_BYTES = 16 * 1024 * 1024;
const MAX_ARCHIVE_FILE_BYTES = 4 * 1024 * 1024;
const MAX_LOCAL_PRESET_FILE_BYTES = MAX_ARCHIVE_FILE_BYTES;
const MAX_SEED_STATE_FILE_BYTES = 1 * 1024 * 1024;
const MAX_SKILL_FILE_BYTES = 2 * 1024 * 1024;
const MAX_ARCHIVE_EXTRACT_FILES = 64;
export const MAX_ARCHIVE_TOTAL_UNPACKED_BYTES = 16 * 1024 * 1024;
const RESERVED_PRESET_BUNDLE_FILES = new Set(['package.json', 'cordis.patch.yml']);
const isPathContained = (rootReal, candidatePath) => isPathWithinRoot(candidatePath, rootReal);
const isStrictlyInsideRoot = (rootReal, candidatePath) => isStrictlyWithinRoot(candidatePath, rootReal);

export async function readFileContainedNoFollow(
  rootReal,
  targetPath,
  { maxBytes = MAX_LOCAL_PRESET_FILE_BYTES, encoding = 'utf8' } = {},
) {
  if (typeof rootReal !== 'string' || !rootReal) {
    throw new Error('readFileContainedNoFollow requires a non-empty root directory');
  }
  if (typeof targetPath !== 'string' || !targetPath) {
    throw new Error('readFileContainedNoFollow requires a non-empty target path');
  }
  const resolvedRoot = resolve(rootReal);
  const rootLstat = await lstat(resolvedRoot);
  if (rootLstat.isSymbolicLink() || !rootLstat.isDirectory()) {
    throw new Error(`refusing to read under symlink or non-directory root: ${resolvedRoot}`);
  }
  const canonicalRoot = await realpath(resolvedRoot);

  const resolvedTarget = isAbsolute(targetPath)
    ? resolve(targetPath)
    : resolve(resolvedRoot, targetPath);
  let rel = relative(canonicalRoot, resolvedTarget);
  if (!rel || rel === '..' || rel.startsWith(`..${sep}`) || rel.startsWith('../') || isAbsolute(rel)) {
    const relFromResolved = relative(resolvedRoot, resolvedTarget);
    if (
      !relFromResolved ||
      relFromResolved === '..' ||
      relFromResolved.startsWith(`..${sep}`) ||
      relFromResolved.startsWith('../') ||
      isAbsolute(relFromResolved)
    ) {
      throw new Error(`refusing to read path outside root: ${targetPath}`);
    }
    rel = relFromResolved;
  }

  const segments = rel.split(sep).filter(Boolean);
  if (segments.length === 0 || segments.some((s) => s === '.' || s === '..' || /[\x00]/.test(s))) {
    throw new Error(`refusing to read unsafe path: ${targetPath}`);
  }

  let cursor = canonicalRoot;
  let targetLstat = null;
  for (let i = 0; i < segments.length; i += 1) {
    cursor = join(cursor, segments[i]);
    const segStat = await lstat(cursor);
    if (segStat.isSymbolicLink()) {
      throw new Error(`refusing to follow symlink while reading: ${targetPath}`);
    }
    const isLast = i === segments.length - 1;
    if (!isLast && !segStat.isDirectory()) {
      throw new Error(`refusing to traverse non-directory segment: ${targetPath}`);
    }
    if (isLast) {
      if (!segStat.isFile()) {
        throw new Error(`refusing to read non-regular file: ${targetPath}`);
      }
      targetLstat = segStat;
    }
  }

  const targetReal = await realpath(cursor);
  if (!isStrictlyInsideRoot(canonicalRoot, targetReal)) {
    throw new Error(`refusing to read file resolving outside root: ${targetPath}`);
  }

  const limit = Number.isFinite(maxBytes) && maxBytes >= 0 ? maxBytes : Number.MAX_SAFE_INTEGER;
  let fh = null;
  try {
    fh = await open(cursor, OPEN_READ_NOFOLLOW_FLAGS);
    const fdStat = await fh.stat();
    if (!fdStat.isFile()) {
      throw new Error(`refusing to read non-regular file: ${targetPath}`);
    }
    if (fdStat.dev !== targetLstat.dev || fdStat.ino !== targetLstat.ino) {
      throw new Error(`file changed identity during open: ${targetPath}`);
    }
    if (fdStat.size > limit) {
      throw new Error(`file exceeds max size (${limit} bytes): ${targetPath}`);
    }
    const data = await readFdBounded(fh, limit, {
      onTooLarge: () => new Error(`file exceeds max size (${limit} bytes): ${targetPath}`),
    });
    return encoding ? data.toString(encoding) : data;
  } catch (err) {
    if (err?.code === 'ELOOP') {
      throw new Error(`refusing to follow symlink while reading: ${targetPath}`);
    }
    throw err;
  } finally {
    if (fh) {
      await fh.close().catch(ignoreCleanupError);
    }
  }
}

/**
 * Atomically write `content` to `join(dirReal, filename)` without ever following symlinks.
 * Rejects symlinked or non-directory `dirReal`, enforces optional `expectedRootReal` containment,
 * refuses existing symlink (including dangling symlink) or non-regular target files, writes to an
 * exclusive `0o600` random sibling temp file with `O_NOFOLLOW`, re-validates directory and target
 * boundaries before `rename`, and cleans up the temp file on any failure.
 */
export async function writeFileAtomicNoFollow(
  dirReal,
  filename,
  content,
  { expectedRootReal = null, mode = 0o600, encoding = 'utf8' } = {},
) {
  if (typeof dirReal !== 'string' || !dirReal) {
    throw new Error('writeFileAtomicNoFollow requires a non-empty target directory');
  }
  if (
    typeof filename !== 'string' ||
    !filename ||
    filename === '.' ||
    filename === '..' ||
    /[\\/\x00]/.test(filename)
  ) {
    throw new Error(`refusing to write unsafe filename: ${filename}`);
  }

  const resolvedDir = resolve(dirReal);
  const dirLstat = await lstat(resolvedDir);
  if (dirLstat.isSymbolicLink() || !dirLstat.isDirectory()) {
    throw new Error(`refusing to write into symlink or non-directory: ${resolvedDir}`);
  }
  const canonicalDir = await realpath(resolvedDir);

  let canonicalExpectedRoot = null;
  if (expectedRootReal) {
    const resolvedExpectedRoot = resolve(expectedRootReal);
    const rootLstat = await lstat(resolvedExpectedRoot);
    if (rootLstat.isSymbolicLink() || !rootLstat.isDirectory()) {
      throw new Error(`refusing to write under symlink or non-directory root: ${resolvedExpectedRoot}`);
    }
    canonicalExpectedRoot = await realpath(resolvedExpectedRoot);
    if (!isPathContained(canonicalExpectedRoot, canonicalDir)) {
      throw new Error(`refusing to write outside expected root: ${resolvedDir}`);
    }
  }

  const targetPath = join(canonicalDir, filename);
  if (!isStrictlyInsideRoot(canonicalDir, targetPath)) {
    throw new Error(`target path escapes directory: ${filename}`);
  }

  const assertTargetSafe = async () => {
    try {
      const st = await lstat(targetPath);
      if (st.isSymbolicLink() || !st.isFile()) {
        throw new Error(`refusing to overwrite symlink or non-regular target: ${targetPath}`);
      }
      const targetReal = await realpath(targetPath);
      if (!isStrictlyInsideRoot(canonicalDir, targetReal)) {
        throw new Error(`target resolves outside directory: ${targetPath}`);
      }
    } catch (err) {
      if (err?.code !== 'ENOENT') throw err;
    }
  };

  await assertTargetSafe();
  const tmpPath = join(canonicalDir, `.${filename}.gbridge-tmp-${process.pid}-${randomBytes(8).toString('hex')}`);
  const payload = Buffer.isBuffer(content) ? content : String(content ?? '');
  await writeFileAtomicSafe(targetPath, payload, {
    encoding: Buffer.isBuffer(content) ? undefined : encoding,
    mode,
    tmpPath,
    beforeRename: async () => {
      const preRenameDirLstat = await lstat(resolvedDir);
      if (
        preRenameDirLstat.isSymbolicLink() ||
        !preRenameDirLstat.isDirectory() ||
        preRenameDirLstat.dev !== dirLstat.dev ||
        preRenameDirLstat.ino !== dirLstat.ino
      ) {
        throw new Error(`target directory changed during atomic write: ${resolvedDir}`);
      }
      const preRenameCanonicalDir = await realpath(resolvedDir);
      if (preRenameCanonicalDir !== canonicalDir) {
        throw new Error(`target directory realpath changed during atomic write: ${resolvedDir}`);
      }
      if (canonicalExpectedRoot && !isPathContained(canonicalExpectedRoot, preRenameCanonicalDir)) {
        throw new Error(`target directory escaped expected root during atomic write: ${resolvedDir}`);
      }
      await assertTargetSafe();
    },
    onUnsafeTarget: () => {
      throw new Error(`refusing to overwrite symlink or non-regular target: ${targetPath}`);
    },
  });
}

/**
 * Validate a relative path for an extra file inside a preset archive/bundle.
 * Rejects empty paths, NUL / C0 control characters (and DEL), and any `/`
 * segment that is empty, `.`, or `..` while allowing legitimate filenames
 * such as `prompt..v2.md`.
 */
export function isSafePresetExtraRelPath(rel) {
  if (typeof rel !== 'string' || !rel) return false;
  if (/[\u0000-\u001f\u007f]/.test(rel)) return false;
  const normalized = rel.replace(/\\/g, '/');
  const segments = normalized.split('/');
  for (const seg of segments) {
    if (!seg || seg === '.' || seg === '..') return false;
  }
  return true;
}

const PROTECTED_PRESET_IDS = new Set(['standard', 'readonly', 'minimal']);

// Module-level map of live hot-registered preset disposers (for non-HMR runtimes like Android slim mode)
const livePresetDisposers = new Map();
const bundledPresetsCache = new Map(); // rootDir -> { ts, items }
const localBundlesCache = new Map(); // rootDir -> { ts, items }
const LOCAL_BUNDLES_CACHE_TTL_MS = 10_000;

function invalidateLocalPresetBundlesCache(rootDir = null) {
  if (rootDir) localBundlesCache.delete(resolve(String(rootDir)));
  else localBundlesCache.clear();
}

// ---------------- Zero-dependency PKZIP writer ----------------

let _crc32Table = null;
function getCrc32Table() {
  if (_crc32Table) return _crc32Table;
  const table = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let k = 0; k < 8; k++) {
      c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    }
    table[i] = c >>> 0;
  }
  _crc32Table = table;
  return table;
}

function crc32(buf) {
  const table = getCrc32Table();
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c = table[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function dateToDos(date = new Date()) {
  const year = Math.max(1980, date.getUTCFullYear());
  const dosDate = (((year - 1980) & 0x7f) << 9) | (((date.getUTCMonth() + 1) & 0x0f) << 5) | (date.getUTCDate() & 0x1f);
  const dosTime = ((date.getUTCHours() & 0x1f) << 11) | ((date.getUTCMinutes() & 0x3f) << 5) | ((date.getUTCSeconds() >> 1) & 0x1f);
  return { dosDate, dosTime };
}

/**
 * Create a standard PKZIP archive buffer from `{ path, content }` entries.
 */
export function buildZipBuffer(entries) {
  const { dosDate, dosTime } = dateToDos();
  const localChunks = [];
  const centralChunks = [];
  let offset = 0;

  for (const entry of entries) {
    const cleanPath = String(entry.path || '')
      .replace(/\\/g, '/')
      .replace(/^\/+/, '');
    if (!isSafePresetExtraRelPath(cleanPath)) continue;
    const nameBuf = Buffer.from(cleanPath, 'utf8');
    const rawBuf = Buffer.isBuffer(entry.content) ? entry.content : Buffer.from(String(entry.content ?? ''), 'utf8');
    const sum = crc32(rawBuf);
    let method = 0;
    let dataBuf = rawBuf;
    if (rawBuf.length >= 32) {
      const deflated = getDeflateRawSync()(rawBuf, { level: 6 });
      if (deflated.length < rawBuf.length) {
        method = 8;
        dataBuf = deflated;
      }
    }

    const localHdr = Buffer.alloc(30);
    localHdr.writeUInt32LE(0x04034b50, 0);
    localHdr.writeUInt16LE(20, 4); // version needed 2.0
    localHdr.writeUInt16LE(0x0800, 6); // UTF-8 filename flag
    localHdr.writeUInt16LE(method, 8);
    localHdr.writeUInt16LE(dosTime, 10);
    localHdr.writeUInt16LE(dosDate, 12);
    localHdr.writeUInt32LE(sum, 14);
    localHdr.writeUInt32LE(dataBuf.length, 18);
    localHdr.writeUInt32LE(rawBuf.length, 22);
    localHdr.writeUInt16LE(nameBuf.length, 26);
    localHdr.writeUInt16LE(0, 28);

    localChunks.push(localHdr, nameBuf, dataBuf);

    const centralHdr = Buffer.alloc(46);
    centralHdr.writeUInt32LE(0x02014b50, 0);
    centralHdr.writeUInt16LE(20, 4); // version made by
    centralHdr.writeUInt16LE(20, 6); // version needed
    centralHdr.writeUInt16LE(0x0800, 8); // UTF-8 flag
    centralHdr.writeUInt16LE(method, 10);
    centralHdr.writeUInt16LE(dosTime, 12);
    centralHdr.writeUInt16LE(dosDate, 14);
    centralHdr.writeUInt32LE(sum, 16);
    centralHdr.writeUInt32LE(dataBuf.length, 20);
    centralHdr.writeUInt32LE(rawBuf.length, 24);
    centralHdr.writeUInt16LE(nameBuf.length, 28);
    centralHdr.writeUInt16LE(0, 30); // extra len
    centralHdr.writeUInt16LE(0, 32); // comment len
    centralHdr.writeUInt16LE(0, 34); // disk number
    centralHdr.writeUInt16LE(0, 36); // internal attrs
    centralHdr.writeUInt32LE(0, 38); // external attrs
    centralHdr.writeUInt32LE(offset, 42);

    centralChunks.push(centralHdr, nameBuf);
    offset += localHdr.length + nameBuf.length + dataBuf.length;
  }

  const centralBuf = Buffer.concat(centralChunks);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(centralChunks.length / 2, 8);
  eocd.writeUInt16LE(centralChunks.length / 2, 10);
  eocd.writeUInt32LE(centralBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);

  return Buffer.concat([...localChunks, centralBuf, eocd]);
}

// ---------------- Standard DSH 0.4 Plugin Template ----------------

// Both supported Cordis loaders evaluate disabled before importing a row. Check the
// profile's package resolver first (desktop), then Node resolution (standalone slots).
export const DSH_PROGRESS_UPDATES_PACKAGE = '@deepseek-ai/dsh-progress-updates';
const PROGRESS_DISABLED = `(() => { try { return !(ctx.get('pluginPackages')?.packageOf?.('${DSH_PROGRESS_UPDATES_PACKAGE}', baseUrl) || process.getBuiltinModule('node:module').createRequire(baseUrl).resolve('${DSH_PROGRESS_UPDATES_PACKAGE}')) } catch { return true } })()`;

export const DEFAULT_STANDARD_PLUGINS_TAIL = `          - id: progress-updates
            name: '@deepseek-ai/dsh-progress-updates'
            disabled: !!js "${PROGRESS_DISABLED}"
          - id: agent-instructions
            name: '@deepseek-ai/dsh-agent-instructions'
            config:
              maxBytes: 65536
          - id: time-context
            name: '@deepseek-ai/dsh-time-context'
          - id: tool-bash
            name: '@deepseek-ai/dsh-tool-bash'
            disabled: !!js process.platform === 'win32'
          - id: tool-pwsh
            name: '@deepseek-ai/dsh-tool-pwsh'
            disabled: !!js process.platform !== 'win32'
          - id: tool-fs
            name: '@deepseek-ai/dsh-tool-fs'
          - id: tool-fs-search
            name: '@deepseek-ai/dsh-tool-fs-search'
            config:
              sampleOverCapGlobResults: false
          - id: tool-jobs
            name: '@deepseek-ai/dsh-tool-jobs'
          - id: tool-schedule
            name: '@deepseek-ai/dsh-tool-schedule'
          - id: skill-filesystem
            name: '@deepseek-ai/dsh-skill-filesystem'
          - id: tool-skill
            name: '@deepseek-ai/dsh-tool-skill'
          - id: command-goal
            name: '@deepseek-ai/dsh-command-goal'
          - id: tool-goal
            name: '@deepseek-ai/dsh-tool-goal'
          - id: planning
            name: cordis:group
            group: true
            isolate:
              planMode: true
            config:
              - id: plan-mode
                name: '@deepseek-ai/dsh-plan-mode'
          - id: compaction
            name: cordis:group
            group: true
            isolate:
              compaction: true
              toolResultPruner: true
            config:
              - id: compaction-basic
                name: '@deepseek-ai/dsh-compaction-basic'
              - id: command-compact
                name: '@deepseek-ai/dsh-command-compact'
              - id: tool-result-pruner
                name: '@deepseek-ai/dsh-compaction-tool-result-pruner'
                config:
                  thresholdChars: 8192
                  headChars: 4096
                  tailChars: 1024
          - id: tool-subagent-control
            name: '@deepseek-ai/dsh-tool-subagent-control'
            config:
              interrupt: false
          - id: tool-subagent
            name: '@deepseek-ai/dsh-tool-subagent'
            config:
              provider: spawn
              toolName: subagent
              modelSelection: true
              modelDiscovery: true
          - id: tool-subagent-fork
            name: '@deepseek-ai/dsh-tool-subagent'
            config:
              provider: fork
              toolName: subagent_fork
          - id: tool-ask-user
            name: '@deepseek-ai/dsh-tool-ask-user'
          - id: tool-todo
            name: '@deepseek-ai/dsh-tool-todo'
            config:
              allowParallelInProgress: true
          - id: tool-web
            name: '@deepseek-ai/dsh-tool-web'
            config:
              fetch: true
              searchTimeoutMs: 60000
          - id: tool-registry-ptc
            name: '@deepseek-ai/dsh-tool-registry-ptc'
          - id: tool-cordis
            name: '@deepseek-ai/dsh-tool-cordis'
          - id: present
            name: '@deepseek-ai/dsh-tool-present'
          - id: tool-document
            name: '@deepseek-ai/dsh-tool-document'
          - id: tool-plugin-manager
            name: '@deepseek-ai/dsh-plugin-manager/tools'
            disabled: true
          - id: tool-plugin-market
            name: '@deepseek-ai/dsh-plugin-market/tools'
            disabled: true`;

// ---------------- DSH 0.4 Preset Compatibility Normalization ----------------
//
// DSH 0.4 removed the legacy workflow plugin family (`@deepseek-ai/dsh-workflow`,
// `@deepseek-ai/dsh-workflow-ptc`, `@deepseek-ai/dsh-tool-workflow`,
// `@deepseek-ai/dsh-client-ui-workflow-run`) and flattened subagent tools out of the
// `delegation` group. PTC is now provided by `@deepseek-ai/dsh-tool-registry-ptc`
// (which also exists on DSH 0.3.0-rc.2). Old presets that still reference the removed
// modules fail with `agent-preset/invalid: workflow-ptc ... never started`; normalize
// them idempotently while preserving unknown plugins and user configuration.

export const DSH_REMOVED_WORKFLOW_PLUGINS = Object.freeze([
  '@deepseek-ai/dsh-workflow',
  '@deepseek-ai/dsh-workflow-ptc',
  '@deepseek-ai/dsh-tool-workflow',
  '@deepseek-ai/dsh-client-ui-workflow-run',
]);
const REMOVED_WORKFLOW_PLUGIN_NAMES = new Set(DSH_REMOVED_WORKFLOW_PLUGINS);
const PTC_CAPABLE_WORKFLOW_PLUGIN_NAMES = new Set([
  '@deepseek-ai/dsh-workflow',
  '@deepseek-ai/dsh-workflow-ptc',
  '@deepseek-ai/dsh-tool-workflow',
]);
export const DSH_TOOL_REGISTRY_PTC_PACKAGE = '@deepseek-ai/dsh-tool-registry-ptc';
export const DSH_TOOL_SUBAGENT_PACKAGE = '@deepseek-ai/dsh-tool-subagent';

function normalizedPluginName(name) {
  return typeof name === 'string' ? name.trim() : '';
}

function isWorkflowPtcCapablePlugin(name) {
  return PTC_CAPABLE_WORKFLOW_PLUGIN_NAMES.has(normalizedPluginName(name));
}

function isRemovedWorkflowPluginName(name) {
  return REMOVED_WORKFLOW_PLUGIN_NAMES.has(normalizedPluginName(name));
}

function normalizeToolSubagentConfigEntry(entry) {
  if (!entry || typeof entry !== 'object' || Array.isArray(entry)) return entry;
  if (entry.name === '@deepseek-ai/dsh-tool-subagent-control' && entry.config == null) {
    return { ...entry, config: { interrupt: false } };
  }
  if (normalizedPluginName(entry.name) !== DSH_TOOL_SUBAGENT_PACKAGE) return entry;
  const cfg = entry.config;
  if (!cfg || typeof cfg !== 'object' || Array.isArray(cfg)) return entry;
  if (!Object.prototype.hasOwnProperty.call(cfg, 'modelSelectionSettings')) return entry;
  const nextCfg = { ...cfg };
  const enabled = nextCfg.modelSelectionSettings === true;
  delete nextCfg.modelSelectionSettings;
  if (enabled) {
    if (nextCfg.modelSelection === undefined) nextCfg.modelSelection = true;
    if (nextCfg.modelDiscovery === undefined) nextCfg.modelDiscovery = true;
  }
  return { ...entry, config: nextCfg };
}

// Share the insertion policy between parsed definitions and lossless YAML blocks.
// Only restore the full tool set for the legacy GrassBag standard template. A
// hand-written preset containing a workflow row alone should only regain PTC.
function completeMigratedRows(rows, state) {
  if (!state.hadPtcCapability) return rows;
  const insert = (id, after) => {
    const name = '@deepseek-ai/dsh-' + id;
    if (state.names.has(name) || rows.some((row) => row?.id === id)) return;
    const index = rows.findIndex((row) => row?.id === after);
    rows.splice(index < 0 ? rows.length : index + 1, 0, { id, name });
  };
  insert('tool-registry-ptc', 'tool-web');
  if (state.names.has(DSH_TOOL_SUBAGENT_PACKAGE) && state.names.has('@deepseek-ai/dsh-persona')) {
    insert('progress-updates', 'persona');
    if (state.names.has('@deepseek-ai/dsh-tool-web') && state.names.has('@deepseek-ai/dsh-tool-present')) {
      insert('tool-cordis', 'tool-registry-ptc');
      insert('tool-document', 'present');
    }
  }
  return rows;
}

function guardProgressRow(entry) {
  if (entry?.name !== DSH_PROGRESS_UPDATES_PACKAGE || entry.disabled) return entry;
  return { ...entry, disabled: { __jsExpr: PROGRESS_DISABLED } };
}

/**
 * Normalize a parsed `plugins` definition tree (live-registration / sidecar shape) for
 * DSH 0.4 compatibility. Pure, idempotent, and preserves unknown plugins/config.
 */
export function normalizePresetPluginsForCompatibility(plugins) {
  if (!Array.isArray(plugins)) return plugins;
  const state = { hadPtcCapability: false, names: new Set() };
  const normalizeList = (list) => {
    const out = [];
    for (const rawEntry of list) {
      if (!rawEntry || typeof rawEntry !== 'object' || Array.isArray(rawEntry)) {
        out.push(rawEntry);
        continue;
      }
      const entryName = normalizedPluginName(rawEntry.name);
      state.names.add(entryName);
      if (isRemovedWorkflowPluginName(entryName)) {
        if (!rawEntry.disabled && isWorkflowPtcCapablePlugin(entryName)) state.hadPtcCapability = true;
        continue;
      }
      let entry = normalizeToolSubagentConfigEntry(rawEntry);
      const isGroup = entryName === 'cordis:group' || entry.group === true;
      const hadWorkflowEngineIsolate = Boolean(
        entry.isolate &&
        typeof entry.isolate === 'object' &&
        !Array.isArray(entry.isolate) &&
        Object.prototype.hasOwnProperty.call(entry.isolate, 'workflowEngine'),
      );
      if (entry.isolate && typeof entry.isolate === 'object' && !Array.isArray(entry.isolate)) {
        const nextIsolate = { ...entry.isolate };
        if (Object.prototype.hasOwnProperty.call(nextIsolate, 'workflowEngine')) {
          delete nextIsolate.workflowEngine;
        }
        if (Object.keys(nextIsolate).length > 0) {
          entry = { ...entry, isolate: nextIsolate };
        } else {
          entry = { ...entry };
          delete entry.isolate;
        }
      }
      if (isGroup && Array.isArray(entry.config)) {
        const normalizedChildren = normalizeList(entry.config);
        const isDelegationGroup = entry.id === 'delegation' || hadWorkflowEngineIsolate;
        if (isDelegationGroup && !entry.isolate && !entry.disabled) {
          // Flatten the legacy `delegation` group (0.4 lifts subagent tools to top level).
          out.push(...normalizedChildren);
          continue;
        }
        if (normalizedChildren.length === 0) continue;
        out.push({ ...entry, config: normalizedChildren });
        continue;
      }
      out.push(guardProgressRow(entry));
    }
    return out;
  };
  const normalized = normalizeList(plugins);
  return completeMigratedRows(normalized, state).map(guardProgressRow);
}

/** Normalize a live-registration definition object (`{ id, name, plugins, ... }`). */
export function normalizePresetDefinitionForCompatibility(definition) {
  if (!definition || typeof definition !== 'object' || Array.isArray(definition) || !Array.isArray(definition.plugins)) {
    return definition;
  }
  return { ...definition, plugins: normalizePresetPluginsForCompatibility(definition.plugins) };
}

function splitPluginEntryBlocks(lines, itemIndent) {
  const header = [];
  const blocks = [];
  let current = null;
  for (const line of lines) {
    const indent = countLeadingSpaces(line);
    const isItem = indent === itemIndent && /^\s*-\s+/.test(line) && !line.trim().startsWith('#');
    if (isItem) {
      if (current) blocks.push(current);
      current = [line];
    } else if (current) {
      current.push(line);
    } else {
      header.push(line);
    }
  }
  if (current) blocks.push(current);
  return { header, blocks };
}

function parsePluginEntryBlockInfo(blockLines, itemIndent) {
  const fieldIndent = itemIndent + 2;
  const info = { id: '', name: '', fieldIndent, disabledIndex: -1 };
  for (const [i, line] of blockLines.entries()) {
    if (i && countLeadingSpaces(line) !== fieldIndent) continue;
    const field = i ? line.trim() : line.trim().replace(/^-\s+/, '');
    const match = /^(id|name|group|disabled):\s*(.*)$/.exec(field);
    if (!match) continue;
    const key = match[1];
    const value = unquoteYamlScalar(match[2].replace(/\s+#.*$/, ''));
    if (key === 'disabled') info.disabledIndex = i;
    info[key] = value;
  }
  info.isGroup = info.name === 'cordis:group' || info.group === 'true';
  return info;
}

function guardProgressBlock(block, info) {
  const { disabledIndex, disabled, fieldIndent } = info;
  if (disabledIndex !== -1 && disabled !== 'false') return block;
  const out = [...block];
  const field = 'disabled: !!js ' + JSON.stringify(PROGRESS_DISABLED);
  if (disabledIndex === -1) out.splice(1, 0, ' '.repeat(fieldIndent) + field);
  else out[disabledIndex] = block[disabledIndex].split('disabled:')[0] + field;
  return out;
}

function stripWorkflowEngineFromIsolateLines(blockLines, fieldIndent) {
  let isolateIdx = -1;
  for (let i = 1; i < blockLines.length; i += 1) {
    const line = blockLines[i];
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith('#')) continue;
    if (countLeadingSpaces(line) === fieldIndent && /^isolate:\s*$/.test(trimmed)) {
      isolateIdx = i;
      break;
    }
  }
  if (isolateIdx < 0) return { lines: blockLines, hadWorkflowEngine: false, hasRemainingIsolate: false };
  let isolateEnd = blockLines.length;
  for (let i = isolateIdx + 1; i < blockLines.length; i += 1) {
    const line = blockLines[i];
    const trimmed = line.trim();
    if (!trimmed) continue;
    if (countLeadingSpaces(line) <= fieldIndent) {
      isolateEnd = i;
      break;
    }
  }
  const isolateBody = blockLines.slice(isolateIdx + 1, isolateEnd);
  const hadWorkflowEngine = isolateBody.some((line) => /^\s*workflowEngine:\s*/.test(line));
  if (!hadWorkflowEngine) return { lines: blockLines, hadWorkflowEngine: false, hasRemainingIsolate: true };
  const remainingBody = isolateBody.filter((line) => !/^\s*workflowEngine:\s*/.test(line));
  const hasRemainingKeys = remainingBody.some((line) => {
    const trimmed = line.trim();
    return trimmed && !trimmed.startsWith('#');
  });
  const nextLines = [
    ...blockLines.slice(0, isolateIdx),
    ...(hasRemainingKeys ? [blockLines[isolateIdx], ...remainingBody] : []),
    ...blockLines.slice(isolateEnd),
  ];
  return {
    lines: nextLines,
    hadWorkflowEngine: true,
    hasRemainingIsolate: hasRemainingKeys,
  };
}

function normalizeToolSubagentYamlBlock(blockLines) {
  const hasExistingModelSelection = blockLines.some((line) => /^\s*modelSelection:\s*/.test(line));
  const hasExistingModelDiscovery = blockLines.some((line) => /^\s*modelDiscovery:\s*/.test(line));
  let insertedModelSelection = hasExistingModelSelection;
  let insertedModelDiscovery = hasExistingModelDiscovery;
  const out = [];
  for (const line of blockLines) {
    const match = /^(\s*)modelSelectionSettings:\s*(.*)$/.exec(line);
    if (!match) {
      out.push(line);
      continue;
    }
    const indent = match[1];
    const enabled = unquoteYamlScalar(match[2]).toLowerCase() === 'true';
    if (!enabled) continue;
    if (!insertedModelSelection) {
      out.push(`${indent}modelSelection: true`);
      insertedModelSelection = true;
    }
    if (!insertedModelDiscovery) {
      out.push(`${indent}modelDiscovery: true`);
      insertedModelDiscovery = true;
    }
  }
  return out;
}

function normalizePluginEntryBlockLines(blockLines, itemIndent, state) {
  const info = parsePluginEntryBlockInfo(blockLines, itemIndent);
  state.names.add(info.name);
  if (isRemovedWorkflowPluginName(info.name)) {
    if ((!info.disabled || info.disabled === 'false') && isWorkflowPtcCapablePlugin(info.name)) state.hadPtcCapability = true;
    return [];
  }
  if (info.name === DSH_PROGRESS_UPDATES_PACKAGE) return guardProgressBlock(blockLines, info);
  if (!info.isGroup) {
    if (info.name === '@deepseek-ai/dsh-tool-subagent-control' &&
        !blockLines.some((line) => /^\s*(?:-\s+)?config:/.test(line))) {
      const pad = ' '.repeat(info.fieldIndent);
      return [blockLines[0], pad + 'config:', pad + '  interrupt: false', ...blockLines.slice(1)];
    }
    if (info.name === DSH_TOOL_SUBAGENT_PACKAGE) {
      return normalizeToolSubagentYamlBlock(blockLines);
    }
    return blockLines;
  }

  const isolateResult = stripWorkflowEngineFromIsolateLines(blockLines, info.fieldIndent);
  const groupLines = isolateResult.lines;
  const isDelegationGroup = info.id === 'delegation' || isolateResult.hadWorkflowEngine;

  // Locate the group's child `config:` list.
  let configIdx = -1;
  for (let i = 0; i < groupLines.length; i += 1) {
    const line = groupLines[i];
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith('#')) continue;
    if (countLeadingSpaces(line) === info.fieldIndent && /^config:\s*$/.test(trimmed)) {
      configIdx = i;
      break;
    }
  }
  let headerLines = [];
  let childLines = [];
  let footerLines = [];
  if (configIdx >= 0) {
    let childEnd = configIdx + 1;
    let childItemIndent = -1;
    for (let i = configIdx + 1; i < groupLines.length; i += 1) {
      const line = groupLines[i];
      const trimmed = line.trim();
      if (!trimmed) {
        childEnd = i + 1;
        continue;
      }
      const ind = countLeadingSpaces(line);
      if (ind <= info.fieldIndent) break;
      if (!trimmed.startsWith('#') && childItemIndent < 0 && /^\s*-\s+/.test(line)) {
        childItemIndent = ind;
      }
      childEnd = i + 1;
    }
    headerLines = groupLines.slice(0, configIdx + 1);
    childLines = groupLines.slice(configIdx + 1, childEnd);
    footerLines = groupLines.slice(childEnd);
    let normalizedChildren = [];
    if (childItemIndent >= 0) {
      const firstChildIdx = childLines.findIndex((line) => {
        const trimmed = line.trim();
        return trimmed && !trimmed.startsWith('#');
      });
      const leadingHeader = firstChildIdx > 0 ? childLines.slice(0, firstChildIdx) : [];
      const blocks = splitPluginEntryBlocks(childLines.slice(firstChildIdx), childItemIndent);
      const out = [...leadingHeader, ...blocks.header];
      for (const block of blocks.blocks) {
        out.push(...normalizePluginEntryBlockLines(block, childItemIndent, state));
      }
      normalizedChildren = out;
    } else {
      normalizedChildren = childLines;
    }
    if (isDelegationGroup && !isolateResult.hasRemainingIsolate && (!info.disabled || info.disabled === 'false') &&
        !footerLines.some((line) => line.trim() && !line.trim().startsWith('#'))) {
      const shift = itemIndent - childItemIndent;
      const flattened = [];
      for (const line of normalizedChildren) {
        if (!line.trim()) {
          flattened.push('');
          continue;
        }
        const ind = countLeadingSpaces(line);
        const nextIndent = Math.max(0, ind + (childItemIndent >= 0 ? shift : 0));
        flattened.push(`${' '.repeat(nextIndent)}${line.slice(ind)}`);
      }
      // A trailing comment belongs to the surrounding list.
      for (const line of footerLines) {
        if (!line.trim()) continue;
        const ind = countLeadingSpaces(line);
        flattened.push(`${' '.repeat(Math.max(0, Math.min(ind, itemIndent)))}${line.slice(ind)}`);
      }
      if (flattened.length === 0) return [];
      // Drop stray header comments only if there are no children; otherwise keep pad consistent.
      return flattened.map((line) => (line.trim() ? line : '')).filter((line, idx, arr) => !(line === '' && (idx === 0 || idx === arr.length - 1)));
    }
    const hasChildren = normalizedChildren.some((line) => line.trim() && !line.trim().startsWith('#'));
    if (!hasChildren) return [];
    return [...headerLines, ...normalizedChildren, ...footerLines];
  }

  // No config list at all: drop empty groups (legacy delegation/empty cordis:group).
  const remainingContent = groupLines.slice(1).some((line) => {
    const trimmed = line.trim();
    return trimmed && !trimmed.startsWith('#');
  });
  if (!remainingContent || isDelegationGroup) return [];
  return groupLines;
}

/**
 * Surgically normalize a Cordis preset patch YAML string: remove legacy workflow plugin
 * entries, flatten the old `delegation` group, strip `workflowEngine` isolation, migrate
 * `modelSelectionSettings`, and add `@deepseek-ai/dsh-tool-registry-ptc` when legacy PTC
 * capability was removed. Idempotent; unrelated lines/comments stay byte-identical.
 */
export function normalizePresetPatchYamlForCompatibility(patchYaml) {
  const original = String(patchYaml ?? '');
  if (!original.trim()) return original;
  const hadCrlf = original.includes('\r\n');
  const input = original.replace(/\r\n/g, '\n');
  const state = { hadPtcCapability: false, names: new Set() };
  const lines = input.split('\n');
  const raw = isRawPluginEntryListYaml(input);
  const key = raw ? -1 : lines.findIndex((line) => /^\s*plugins:\s*(?:#.*)?$/.test(line));
  if (!raw && key < 0) return original;
  const start = key + 1;
  const keyIndent = raw ? -1 : countLeadingSpaces(lines[key]);
  let end = start;
  let itemIndent = -1;
  for (; end < lines.length; end++) {
    const line = lines[end];
    if (!line.trim() || line.trim().startsWith('#')) continue;
    const indent = countLeadingSpaces(line);
    if (indent < keyIndent || (indent === keyIndent && !line.trim().startsWith('- '))) break;
    if (itemIndent === -1) {
      if (!line.trim().startsWith('- ')) return original;
      itemIndent = indent;
    }
  }
  if (itemIndent === -1) return original;
  // Keep trailing line breaks outside the final block, even when that block is removed.
  while (end > start && !lines[end - 1].trim()) end--;
  const region = splitPluginEntryBlocks(lines.slice(start, end), itemIndent);
  const normalized = region.blocks.flatMap((block) => normalizePluginEntryBlockLines(block, itemIndent, state));
  const split = splitPluginEntryBlocks(normalized, itemIndent);
  const rows = split.blocks.map((block) => ({ ...parsePluginEntryBlockInfo(block, itemIndent), block }));
  const pad = ' '.repeat(itemIndent);
  const rendered = completeMigratedRows(rows, state).flatMap((row) => {
    if (row.block) return row.block;
    const block = [pad + '- id: ' + row.id, pad + "  name: '" + row.name + "'"];
    return row.name === DSH_PROGRESS_UPDATES_PACKAGE
      ? guardProgressBlock(block, parsePluginEntryBlockInfo(block, itemIndent))
      : block;
  });
  const resultLines = [
    ...lines.slice(0, start), ...region.header, ...split.header, ...rendered, ...lines.slice(end),
  ];
  let out = resultLines.join('\n');
  if (out === input) return original;
  if (hadCrlf) out = out.replace(/\n/g, '\r\n');
  return out;
}

// ---------------- Path & ID Helpers ----------------

function safeGetCtxService(ctx, name) {
  if (!ctx || typeof ctx !== 'object') return undefined;
  if (typeof ctx.get === 'function') {
    try {
      return ctx.get(name);
    } catch (err) {
      ignoreCleanupError(err);
      return undefined;
    }
  }
  return ctx[name];
}

export function getPresetsRoot(ctx) {
  const fromCtx = safeGetCtxService(ctx, 'gbridgePresetsRoot');
  const override = (typeof fromCtx === 'string' && fromCtx.trim())
    ? fromCtx.trim()
    : process.env.GB_PRESETS_ROOT;
  if (override && typeof override === 'string') return override;
  const dshHome = process.env.DSH_HOME || join(homedir(), '.dsh');
  return join(dshHome, 'grassbag-presets');
}

// ---------------- Bundled (built-in) preset seeding ----------------
//
// Presets shipped inside this plugin (`presets/<dir>/package.json` with
// `grassbagPreset.bundled === true`) are seeded into `<dshHome>/grassbag-presets/<id>` on every
// boot. Seeding is content-hash based so that:
//   - a fresh install / an install upgraded from a GrassBag release that never shipped the preset
//     gets it materialized, live-registered and immediately selectable;
//   - devices that already imported the very same preset by hand are adopted (no duplicate);
//   - user-edited copies are never clobbered;
//   - a user-deleted bundled preset is not resurrected until the bundled revision is bumped.

const BUNDLED_STATE_FILENAME = '.grassbag-bundled-state.json';
const BUNDLED_STATE_SCHEMA = 1;

let bundledPresetsSeeded = false;
let bundledPresetsSeedPromise = null;
let bundledSkillsSeeded = false;
let bundledSkillsSeedPromise = null;

function getDshSkillsRoot(ctx) {
  const fromCtx = ctx?.config?.dshHome || ctx?.dshHome;
  if (fromCtx && typeof fromCtx === 'string') return join(fromCtx, 'skills');
  const dshHome = process.env.DSH_HOME || join(homedir(), '.dsh');
  return join(dshHome, 'skills');
}

export function getBundledSkillsDir() {
  const override = String(process.env.GB_BUNDLED_SKILLS_DIR || '').trim();
  if (override) return override;
  try {
    return fileURLToPath(new URL('../skills/', import.meta.url));
  } catch (err) {
    ignoreCleanupError(err);
    return '';
  }
}

const isSafeSkillSeg = (n) => typeof n === 'string' && n.length > 0 && !n.startsWith('.') && n !== '..' && !/[\\/\x00]/.test(n);

async function collectBundledSkillFiles(rootReal, curDir, rel = '', out = []) {
  for (const d of (await readdir(curDir, { withFileTypes: true })).sort((a, b) => a.name.localeCompare(b.name))) {
    if (d.isSymbolicLink() || !isSafeSkillSeg(d.name)) continue;
    const abs = join(curDir, d.name);
    const absStat = await lstat(abs);
    if (absStat.isSymbolicLink()) continue;
    const absReal = await realpath(abs);
    if (!isPathContained(rootReal, absReal)) continue;
    const nextRel = rel ? `${rel}/${d.name}` : d.name;
    if (absStat.isDirectory()) await collectBundledSkillFiles(rootReal, absReal, nextRel, out);
    else if (absStat.isFile()) {
      const content = await readFileContainedNoFollow(rootReal, absReal, { maxBytes: MAX_SKILL_FILE_BYTES });
      out.push({ relPath: nextRel, content, hash: sha256OfText(content) });
    }
  }
  return out;
}

async function resolveSafeSkillTarget(dstReal, relPath) {
  const segs = relPath.split('/');
  if (!segs.length || !segs.every(isSafeSkillSeg)) throw new Error(`unsafe skill path: ${relPath}`);
  let cursor = dstReal;
  for (let i = 0; i < segs.length - 1; i += 1) {
    cursor = join(cursor, segs[i]);
    let exists = false;
    try {
      const st = await lstat(cursor);
      if (st.isSymbolicLink() || !st.isDirectory()) {
        throw new Error(`symlink or non-directory refused: ${relPath}`);
      }
      exists = true;
    } catch (e) {
      if (e?.code !== 'ENOENT') throw e;
    }
    if (!exists) {
      try {
        await mkdir(cursor);
      } catch (e) {
        if (e?.code !== 'EEXIST') throw e;
      }
      const st = await lstat(cursor);
      if (st.isSymbolicLink() || !st.isDirectory()) {
        throw new Error(`symlink or non-directory refused: ${relPath}`);
      }
    }
    const nextReal = await realpath(cursor);
    if (!isStrictlyInsideRoot(dstReal, nextReal)) {
      throw new Error(`target escapes root: ${relPath}`);
    }
    cursor = nextReal;
  }
  const fileName = segs[segs.length - 1];
  const dstFile = join(cursor, fileName);
  if (!isStrictlyInsideRoot(dstReal, dstFile)) {
    throw new Error(`skill path escapes root: ${relPath}`);
  }
  try {
    const fileStat = await lstat(dstFile);
    if (fileStat.isSymbolicLink() || !fileStat.isFile()) {
      throw new Error(`symlink or non-regular file refused: ${relPath}`);
    }
  } catch (e) {
    if (e?.code !== 'ENOENT') throw e;
  }
  return { parentDir: cursor, fileName, dstFile };
}

async function seedBundledSkills({ ctx, logger = null }) {
  const summary = { seeded: [], upgraded: [], kept: [], errors: [] };
  const bundledRoot = getBundledSkillsDir();
  if (!bundledRoot) return summary;
  const resolvedBundledRoot = resolve(bundledRoot);
  let bundledRootReal;
  try {
    const brStat = await lstat(resolvedBundledRoot);
    if (brStat.isSymbolicLink() || !brStat.isDirectory()) {
      logSuppressed(logger, 'preset-manager', new Error('bundled skills root is symlink or non-directory'), {
        level: 'warn',
        detail: 'refusing to read unsafe bundled skills dir',
      });
      return summary;
    }
    bundledRootReal = await realpath(resolvedBundledRoot);
  } catch (err) {
    if (err?.code !== 'ENOENT') {
      logSuppressed(logger, 'preset-manager', err, { detail: 'failed to stat bundled skills dir' });
    }
    return summary;
  }

  let entries = [];
  try {
    entries = await readdir(bundledRootReal, { withFileTypes: true });
  } catch (err) {
    logSuppressed(logger, 'preset-manager', err, { detail: 'failed to read bundled skills dir' });
    return summary;
  }

  const targetRoot = resolve(getDshSkillsRoot(ctx));
  let targetRootReal;
  try {
    let targetRootExists = false;
    try {
      const trStat = await lstat(targetRoot);
      if (trStat.isSymbolicLink() || !trStat.isDirectory()) {
        throw new Error(`unsafe skills root: ${targetRoot}`);
      }
      targetRootExists = true;
    } catch (err) {
      if (err?.code !== 'ENOENT') throw err;
    }
    if (!targetRootExists) {
      const dshHomeDir = dirname(targetRoot);
      try {
        const homeStat = await lstat(dshHomeDir);
        if (homeStat.isSymbolicLink() || !homeStat.isDirectory()) {
          throw new Error(`unsafe dshHome dir: ${dshHomeDir}`);
        }
      } catch (homeErr) {
        if (homeErr?.code !== 'ENOENT') throw homeErr;
      }
      await mkdir(targetRoot, { recursive: true });
      const createdStat = await lstat(targetRoot);
      if (createdStat.isSymbolicLink() || !createdStat.isDirectory()) {
        throw new Error(`unsafe skills root: ${targetRoot}`);
      }
    }
    targetRootReal = await realpath(targetRoot);
  } catch (err) {
    summary.errors.push({ id: '*', error: String(err?.message || err) });
    logSuppressed(logger, 'preset-manager', err, { level: 'warn', detail: 'bundled skills target root check failed' });
    return summary;
  }

  for (const dirent of entries) {
    if (!dirent.isDirectory() || dirent.isSymbolicLink() || !isSafeSkillSeg(dirent.name)) continue;
    const skillName = dirent.name;
    const srcDir = join(bundledRootReal, skillName);
    let srcReal;
    try {
      const srcStat = await lstat(srcDir);
      if (srcStat.isSymbolicLink() || !srcStat.isDirectory()) continue;
      srcReal = await realpath(srcDir);
      if (!isStrictlyInsideRoot(bundledRootReal, srcReal)) continue;
      const skillMdStat = await lstat(join(srcReal, 'SKILL.md'));
      if (skillMdStat.isSymbolicLink() || !skillMdStat.isFile()) continue;
    } catch (err) {
      if (err?.code === 'ENOENT') continue;
      summary.errors.push({ id: skillName, error: String(err?.message || err) });
      logSuppressed(logger, 'preset-manager', err, { level: 'warn', detail: `bundled skill source check failed (${skillName})` });
      continue;
    }
    try {
      const bundledFiles = await collectBundledSkillFiles(srcReal, srcReal);
      if (!bundledFiles.some((f) => f.relPath === 'SKILL.md')) continue;
      const dstDir = join(targetRootReal, skillName);
      if (!isStrictlyInsideRoot(targetRootReal, dstDir)) continue;
      let dstDirExists = false;
      try {
        const st = await lstat(dstDir);
        if (st.isSymbolicLink() || !st.isDirectory()) throw new Error(`unsafe skill dir: ${skillName}`);
        dstDirExists = true;
      } catch (err) {
        if (err?.code !== 'ENOENT') throw err;
      }
      if (!dstDirExists) {
        await mkdir(dstDir);
        const st = await lstat(dstDir);
        if (st.isSymbolicLink() || !st.isDirectory()) throw new Error(`unsafe skill dir: ${skillName}`);
      }
      const dstReal = await realpath(dstDir);
      if (!isStrictlyInsideRoot(targetRootReal, dstReal)) {
        throw new Error(`skill dir escapes root: ${skillName}`);
      }
      let hadSkill = false;
      try {
        const skillStat = await lstat(join(dstReal, 'SKILL.md'));
        if (skillStat.isSymbolicLink() || !skillStat.isFile()) {
          throw new Error(`unsafe skill file: SKILL.md`);
        }
        hadSkill = true;
      } catch (err) {
        if (err?.code !== 'ENOENT') throw err;
      }
      const metaFile = join(dstReal, '.grassbag-skill-seed.json');
      let prevMeta = null;
      try {
        const metaStat = await lstat(metaFile);
        if (metaStat.isSymbolicLink() || !metaStat.isFile()) {
          throw new Error(`refusing to access symlink or non-regular seed metadata: ${metaFile}`);
        }
        const rawMeta = await readFileContainedNoFollow(dstReal, metaFile, { maxBytes: MAX_SEED_STATE_FILE_BYTES });
        try {
          prevMeta = JSON.parse(rawMeta);
        } catch {
          prevMeta = null;
        }
      } catch (err) {
        if (err?.code !== 'ENOENT') throw err;
      }
      const prevFiles = (prevMeta?.files && typeof prevMeta.files === 'object') ? { ...prevMeta.files } : {};
      if (!Object.prototype.hasOwnProperty.call(prevFiles, 'SKILL.md') && typeof prevMeta?.hash === 'string' && prevMeta.hash) {
        prevFiles['SKILL.md'] = prevMeta.hash;
      }
      const nextFiles = { ...prevFiles };
      let wroteNew = false;
      let wroteUpgrade = false;
      for (const file of bundledFiles) {
        const { parentDir, fileName, dstFile } = await resolveSafeSkillTarget(dstReal, file.relPath);
        let existingContent = null;
        try {
          existingContent = await readFileContainedNoFollow(dstReal, dstFile, { maxBytes: MAX_SKILL_FILE_BYTES });
        } catch (readErr) {
          if (readErr?.code !== 'ENOENT') throw readErr;
        }
        if (existingContent !== null) {
          const existingHash = sha256OfText(existingContent);
          if (existingHash === file.hash) {
            nextFiles[file.relPath] = file.hash;
          } else if (typeof prevFiles[file.relPath] === 'string' && prevFiles[file.relPath] === existingHash) {
            await writeFileAtomicNoFollow(parentDir, fileName, file.content, { expectedRootReal: dstReal });
            nextFiles[file.relPath] = file.hash;
            wroteUpgrade = true;
          } else {
            nextFiles[file.relPath] = null;
          }
        } else {
          await writeFileAtomicNoFollow(parentDir, fileName, file.content, { expectedRootReal: dstReal });
          nextFiles[file.relPath] = file.hash;
          wroteNew = true;
        }
      }
      if (wroteNew || wroteUpgrade || !prevMeta?.files || Object.keys(nextFiles).some((k) => prevFiles[k] !== nextFiles[k])) {
        const tsKey = hadSkill ? 'updatedAt' : 'seededAt';
        await writeFileAtomicNoFollow(
          dstReal,
          '.grassbag-skill-seed.json',
          JSON.stringify({ hash: nextFiles['SKILL.md'] || null, files: nextFiles, [tsKey]: new Date().toISOString() }, null, 2),
          { expectedRootReal: targetRootReal },
        );
      }
      if (!hadSkill) summary.seeded.push(skillName);
      else if (wroteUpgrade || wroteNew) summary.upgraded.push(skillName);
      else summary.kept.push(skillName);
    } catch (err) {
      summary.errors.push({ id: skillName, error: String(err?.message || err) });
      logSuppressed(logger, 'preset-manager', err, { level: 'warn', detail: `bundled skill seeding failed (${skillName})` });
    }
  }
  return summary;
}

export async function ensureBundledSkillsSeeded({ ctx, logger = null, force = false } = {}) {
  const empty = { seeded: [], upgraded: [], kept: [], errors: [] };
  const targetRoot = getDshSkillsRoot(ctx);
  if (!force && bundledSkillsSeeded === targetRoot) return empty;
  if (bundledSkillsSeedPromise) return bundledSkillsSeedPromise;
  bundledSkillsSeedPromise = seedBundledSkills({ ctx, logger: logger ?? ctx?.logger ?? null })
    .then((summary) => {
      if (summary.errors.length === 0) bundledSkillsSeeded = targetRoot;
      return summary;
    })
    .catch((err) => {
      logSuppressed(logger ?? ctx?.logger, 'preset-manager', err, { level: 'warn', detail: 'bundled skills seeding failed' });
      return empty;
    })
    .finally(() => {
      bundledSkillsSeedPromise = null;
    });
  return bundledSkillsSeedPromise;
}

function sha256OfText(text) {
  return createHash('sha256').update(String(text ?? ''), 'utf8').digest('hex');
}

/**
 * Directory holding bundled preset packages. Ships next to `lib/` in both the Android
 * `gbridge.gbag` overlay and the published `dsh-gbridge.tgz`.
 */
export function getBundledPresetsDir() {
  const override = String(process.env.GB_BUNDLED_PRESETS_DIR || '').trim();
  if (override) return override;
  try {
    return fileURLToPath(new URL('../presets/', import.meta.url));
  } catch (err) {
    ignoreCleanupError(err);
    return '';
  }
}

function resolvePresetJsExprSentinels(node) {
  if (Array.isArray(node)) return node.map(resolvePresetJsExprSentinels);
  if (node && typeof node === 'object') {
    const keys = Object.keys(node);
    if (keys.length === 1 && keys[0] === '__jsExpr' && typeof node.__jsExpr === 'string') {
      const evaluated = evaluateSafeCordisJsExpr(node.__jsExpr);
      return evaluated !== undefined ? evaluated : { __jsExpr: node.__jsExpr };
    }
    const out = {};
    for (const key of keys) out[key] = resolvePresetJsExprSentinels(node[key]);
    return out;
  }
  return node;
}

/**
 * Load the precompiled live-registration definition (`preset.definition.json`) shipped next to a
 * bundled preset. It must match the current `cordis.patch.yml` hash; on mismatch we ignore it and
 * let `js-yaml` (when available) parse the YAML instead, so a stale sidecar can never register a
 * preset that differs from what is written to disk.
 */
async function readBundledPresetDefinition(dir, contentHash, logger = null) {
  const defPath = join(dir, 'preset.definition.json');
  try {
    const raw = await readFileContainedNoFollow(dir, defPath, { maxBytes: MAX_LOCAL_PRESET_FILE_BYTES });
    const payload = JSON.parse(raw);
    if (!payload || payload.schemaVersion !== 1 || !payload.definition) return null;
    if (String(payload.sourceSha256 || '') !== contentHash) {
      logSuppressed(logger, 'preset-manager', new Error('sidecar hash mismatch'), {
        level: 'warn',
        detail: `bundled preset definition for ${dir} is out of sync with cordis.patch.yml`,
      });
      return null;
    }
    const definition = resolvePresetJsExprSentinels(payload.definition);
    if (!definition || typeof definition.id !== 'string' || !Array.isArray(definition.plugins)) return null;
    return normalizePresetDefinitionForCompatibility(definition);
  } catch (err) {
    if (err?.code === 'ENOENT') return null;
    logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: `failed to read ${defPath}` });
    return null;
  }
}

export async function listBundledPresets(logger = null) {
  const root = getBundledPresetsDir();
  if (!root) return [];
  const resolvedRoot = resolve(root);
  const cached = bundledPresetsCache.get(resolvedRoot);
  if (cached && (Date.now() - cached.ts) < 60_000) {
    return cached.items;
  }
  let rootReal;
  try {
    const rootStat = await lstat(resolvedRoot);
    if (rootStat.isSymbolicLink() || !rootStat.isDirectory()) {
      logSuppressed(logger, 'preset-manager', new Error('bundled presets root is symlink or non-directory'), {
        level: 'warn',
        detail: `refusing to scan unsafe bundled presets root ${resolvedRoot}`,
      });
      return [];
    }
    rootReal = await realpath(resolvedRoot);
  } catch (err) {
    if (err?.code !== 'ENOENT') {
      logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: 'stat bundled presets failed' });
    }
    return [];
  }
  let dirents = [];
  try {
    dirents = await readdir(rootReal, { withFileTypes: true });
  } catch (err) {
    logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: 'readdir bundled presets failed' });
    return [];
  }
  const items = await Promise.all(
    dirents.filter((d) => d.isDirectory() && !d.isSymbolicLink()).map(async (d) => {
      const dir = join(rootReal, d.name);
      try {
        const dirStat = await lstat(dir);
        if (dirStat.isSymbolicLink() || !dirStat.isDirectory()) return null;
        const dirReal = await realpath(dir);
        if (!isStrictlyInsideRoot(rootReal, dirReal)) return null;
        const pkgPath = join(dirReal, 'package.json');
        const pkg = JSON.parse(await readFileContainedNoFollow(dirReal, pkgPath, { maxBytes: MAX_LOCAL_PRESET_FILE_BYTES }));
        const seed = pkg?.grassbagPreset;
        if (!seed || seed.bundled !== true) return null;
        const patchRel = String(pkg?.dsh?.bundle?.patch || './cordis.patch.yml').replace(/^\.\//, '');
        const patchPath = resolve(dirReal, patchRel);
        if (!isStrictlyInsideRoot(dirReal, patchPath)) return null;
        const patchYaml = await readFileContainedNoFollow(dirReal, patchPath, { maxBytes: MAX_LOCAL_PRESET_FILE_BYTES });
        const contentHash = sha256OfText(patchYaml);
        const meta = parsePresetYamlMeta(patchYaml);
        const id = sanitizePresetId(seed.id || meta.id || d.name);
        return {
          id,
          dir: dirReal,
          revision: Number.isFinite(Number(seed.bundledRev)) ? Number(seed.bundledRev) : 1,
          bundleName: String(pkg.name || bundleNameForPresetId(id)),
          name: String(seed.name || meta.name || id),
          description: String(seed.description ?? meta.description ?? ''),
          setAsDefault: seed.setAsDefault === true,
          origin: String(seed.bundledFrom || d.name),
          patchYaml,
          contentHash,
          definition: await readBundledPresetDefinition(dirReal, contentHash, logger),
        };
      } catch (err) {
        if (err?.code === 'ENOENT') return null;
        logSuppressed(logger, 'preset-manager', err, { level: 'warn', detail: `failed to read bundled preset ${d.name}` });
        return null;
      }
    }),
  );
  const result = items.filter(Boolean);
  bundledPresetsCache.set(resolvedRoot, { ts: Date.now(), items: result });
  return result;
}

export async function readBundledSeedState(ctx, logger = null) {
  const empty = { schemaVersion: BUNDLED_STATE_SCHEMA, presets: {} };
  const rootDir = resolve(getPresetsRoot(ctx));
  try {
    const rootStat = await lstat(rootDir);
    if (rootStat.isSymbolicLink() || !rootStat.isDirectory()) {
      logSuppressed(logger, 'preset-manager', new Error('presets root is symlink or non-directory'), {
        level: 'warn',
        detail: 'read bundled seed state refused unsafe presets root',
      });
      return empty;
    }
    const rootReal = await realpath(rootDir);
    const statePath = join(rootReal, BUNDLED_STATE_FILENAME);
    const raw = await readFileContainedNoFollow(rootReal, statePath, { maxBytes: MAX_SEED_STATE_FILE_BYTES });
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed !== 'object' || !parsed.presets || typeof parsed.presets !== 'object') {
      return empty;
    }
    return { schemaVersion: BUNDLED_STATE_SCHEMA, ...parsed, presets: parsed.presets };
  } catch (err) {
    if (err?.code !== 'ENOENT') {
      logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: 'read bundled seed state failed' });
    }
    return empty;
  }
}

async function writeBundledSeedState(ctx, state, logger = null) {
  const rootDir = resolve(getPresetsRoot(ctx));
  try {
    let rootExists = false;
    try {
      const rootStat = await lstat(rootDir);
      if (rootStat.isSymbolicLink() || !rootStat.isDirectory()) {
        throw new Error(`refusing to write bundled seed state under symlink or non-directory root: ${rootDir}`);
      }
      rootExists = true;
    } catch (err) {
      if (err?.code !== 'ENOENT') throw err;
    }
    if (!rootExists) {
      await mkdir(rootDir, { recursive: true });
      const createdStat = await lstat(rootDir);
      if (createdStat.isSymbolicLink() || !createdStat.isDirectory()) {
        throw new Error(`refusing to write bundled seed state under symlink or non-directory root: ${rootDir}`);
      }
    }
    const rootReal = await realpath(rootDir);
    await writeFileAtomicNoFollow(
      rootReal,
      BUNDLED_STATE_FILENAME,
      `${JSON.stringify(state, null, 2)}\n`,
      { expectedRootReal: rootReal },
    );
  } catch (err) {
    logSuppressed(logger, 'preset-manager', err, { level: 'warn', detail: 'write bundled seed state failed' });
  }
}

async function readBundledExtraFiles(dir, logger = null) {
  const extraFiles = [];
  let dirReal;
  try {
    const resolvedDir = resolve(dir);
    const dirStat = await lstat(resolvedDir);
    if (dirStat.isSymbolicLink() || !dirStat.isDirectory()) return extraFiles;
    dirReal = await realpath(resolvedDir);
  } catch (err) {
    ignoreCleanupError(err);
    return extraFiles;
  }
  let dirents = [];
  try {
    dirents = await readdir(dirReal, { withFileTypes: true });
  } catch (err) {
    ignoreCleanupError(err);
    return extraFiles;
  }
  for (const d of dirents) {
    if (!d.isFile() || d.isSymbolicLink() || !/\.(md|txt)$/i.test(d.name)) continue;
    try {
      extraFiles.push({
        path: d.name,
        content: await readFileContainedNoFollow(dirReal, join(dirReal, d.name), {
          maxBytes: MAX_LOCAL_PRESET_FILE_BYTES,
          encoding: null,
        }),
      });
    } catch (err) {
      logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: `read bundled extra file ${d.name} failed` });
    }
  }
  return extraFiles;
}

function planBundledPresetAction({ bundled, local, stateEntry }) {
  if (!local) {
    const removedRev = Number(stateEntry?.removedRev || 0);
    if (stateEntry?.removedAt && removedRev >= bundled.revision) {
      return { action: 'skip', reason: 'removed-by-user' };
    }
    return { action: 'install', reason: 'missing' };
  }
  const localHash = sha256OfText(local.rawPatchYaml);
  if (localHash === bundled.contentHash) return { action: 'adopt', reason: 'content-match', localHash };
  // Never overwrite a user-modified copy (neither on the next boot nor after a revision bump).
  if (local?.grassbagPreset?.userModified === true || stateEntry?.state === 'kept-local') {
    return { action: 'keep', reason: 'user-modified', localHash };
  }
  const seededHash = stateEntry?.hash ? String(stateEntry.hash) : '';
  const pkgHash = local?.grassbagPreset?.bundled === true ? String(local.grassbagPreset.contentHash || '') : '';
  if ((seededHash && seededHash === localHash) || (pkgHash && pkgHash === localHash)) {
    return { action: 'upgrade', reason: 'bundled-rev-bumped', localHash };
  }
  return { action: 'keep', reason: 'user-modified', localHash };
}

async function seedBundledPresets({ ctx, gateway = null, hub = null, peer = null, logger = null }) {
  const summary = {
    seeded: [],
    upgraded: [],
    adopted: [],
    kept: [],
    skipped: [],
    errors: [],
    incomplete: false,
  };
  const bundledList = await listBundledPresets(logger);
  if (bundledList.length === 0) return summary;

  const state = await readBundledSeedState(ctx, logger);
  const localById = new Map(
    (await scanLocalPresetBundles(getPresetsRoot(ctx), logger)).map((p) => [p.id, p]),
  );
  let stateDirty = false;

  for (const bundled of bundledList) {
    const local = localById.get(bundled.id) || null;
    const stateEntry = state.presets[bundled.id] || null;
    const plan = planBundledPresetAction({ bundled, local, stateEntry });

    if (plan.action === 'skip') {
      summary.skipped.push(bundled.id);
      continue;
    }

    if (plan.action === 'keep') {
      summary.kept.push(bundled.id);
      const nextEntry = {
        revision: bundled.revision,
        // Keep `hash` null (NEVER store `plan.localHash` into `hash`!) so a subsequent boot
        // never mistakes the user's edited hash for an unmodified seeded copy and overwrites it.
        hash: null,
        userHash: plan.localHash,
        state: 'kept-local',
        name: bundled.name,
        checkedAt: new Date().toISOString(),
        removedAt: null,
        removedRev: null,
      };
      const prev = stateEntry || {};
      if (
        prev.revision !== nextEntry.revision ||
        prev.hash !== null ||
        prev.userHash !== nextEntry.userHash ||
        prev.state !== nextEntry.state
      ) {
        state.presets[bundled.id] = { ...prev, ...nextEntry };
        stateDirty = true;
      }
      continue;
    }

    // Zero-write fast-path for already-seeded bundled presets: avoid destructive `rm -rf` + copy
    // and avoid emitting spurious `presets.changed` events on every warm boot!
    if (
      plan.action === 'adopt' &&
      local?.grassbagPreset?.bundled === true &&
      local.grassbagPreset.contentHash === bundled.contentHash &&
      Number(local.grassbagPreset.bundledRev || 0) === bundled.revision
    ) {
      try {
        let liveVisible = livePresetDisposers.has(bundled.id);
        let restartRequired = false;
        if (!liveVisible) {
          const liveReg = await registerLocalPresetLive(ctx, bundled.id, local.rawPatchYaml, logger, bundled.definition);
          liveVisible = Boolean(liveReg.registered || liveReg.alreadyRegisteredByBundle);
          restartRequired = !liveVisible && Boolean(liveReg.alreadyRegisteredByBundle);
        }
        const prev = stateEntry || {};
        if (
          prev.revision !== bundled.revision ||
          prev.hash !== bundled.contentHash ||
          prev.state !== 'adopted' ||
          prev.liveVisible !== liveVisible ||
          prev.removedAt != null
        ) {
          state.presets[bundled.id] = {
            ...prev,
            revision: bundled.revision,
            hash: bundled.contentHash,
            state: 'adopted',
            name: bundled.name,
            appliedAt: prev.appliedAt || new Date().toISOString(),
            removedAt: null,
            removedRev: null,
            liveVisible,
            pendingRestart: restartRequired,
            bundleName: local.bundleName || bundled.bundleName,
          };
          stateDirty = true;
        }
        summary.adopted.push(bundled.id);
        if (!liveVisible && !gateway) summary.incomplete = true;
        continue;
      } catch (err) {
        logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: `fast adopt fallback for ${bundled.id}` });
      }
    }

    // install / upgrade / un-adopted legacy adopt go through the full materialize pipeline so the
    // preset is written to disk, live-registered, and (when needed) installed via `pluginManager/installBundle`.
    try {
      const result = await materializeAndInstallPreset({
        ctx,
        gateway,
        hub,
        peer,
        presetId: bundled.id,
        bundleName: bundled.bundleName,
        name: bundled.name,
        description: bundled.description,
        patchYaml: bundled.patchYaml,
        liveDefinition: bundled.definition,
        extraFiles: await readBundledExtraFiles(bundled.dir, logger),
        importMeta: {
          format: 'bundled',
          bundled: true,
          bundledRev: bundled.revision,
          bundledFrom: bundled.origin,
          contentHash: bundled.contentHash,
          seededAt: new Date().toISOString(),
        },
        setAsDefault: bundled.setAsDefault,
      });
      const label = plan.action === 'upgrade' ? 'upgraded' : (plan.action === 'adopt' ? 'adopted' : 'installed');
      state.presets[bundled.id] = {
        revision: bundled.revision,
        hash: bundled.contentHash,
        state: label,
        name: bundled.name,
        appliedAt: new Date().toISOString(),
        removedAt: null,
        removedRev: null,
        liveVisible: result?.liveVisible === true,
        pendingRestart: result?.restartRequired === true,
        bundleName: result?.bundleName || bundled.bundleName,
      };
      stateDirty = true;
      if (plan.action === 'upgrade') summary.upgraded.push(bundled.id);
      else if (plan.action === 'adopt') summary.adopted.push(bundled.id);
      else summary.seeded.push(bundled.id);
      if (result?.liveVisible !== true && !gateway) summary.incomplete = true;
    } catch (err) {
      summary.incomplete = true;
      summary.errors.push({ id: bundled.id, error: String(err?.message || err) });
      logSuppressed(logger, 'preset-manager', err, { level: 'warn', detail: `bundled preset seeding failed (${bundled.id})` });
    }
  }

  if (stateDirty) await writeBundledSeedState(ctx, state, logger);
  return summary;
}

/**
 * Idempotent, coalesced bundled-preset seeding. Safe to call from boot, `GET /presets`,
 * `POST /sessions`, or any other lazy path; only the first successful pass does real work.
 */
export async function ensureBundledPresetsSeeded({ ctx, gateway = null, hub = null, peer = null, logger = null } = {}) {
  const empty = { seeded: [], upgraded: [], adopted: [], kept: [], skipped: [], errors: [], incomplete: false };
  // Also ensure built-in GrassBag Skills (e.g. grassbag-miniapp-builder) are seeded into `<dshHome>/skills/`
  // so every Agent Preset (standard, 小码酱, custom presets) can invoke them natively.
  await ensureBundledSkillsSeeded({ ctx, logger: logger ?? ctx?.logger ?? null }).catch(() => {});
  if (bundledPresetsSeeded) return empty;
  if (!ctx) return empty;
  if (bundledPresetsSeedPromise) return bundledPresetsSeedPromise;
  bundledPresetsSeedPromise = seedBundledPresets({ ctx, gateway, hub, peer, logger: logger ?? ctx?.logger ?? null })
    .then((summary) => {
      // Retry later (e.g. from `GET /presets`, where a live gateway is available) only when the
      // materialized preset could not be made live and we had no gateway for the bundle fallback.
      bundledPresetsSeeded = summary.errors.length === 0 && !summary.incomplete;
      return summary;
    })
    .catch((err) => {
      logSuppressed(logger ?? ctx?.logger, 'preset-manager', err, { level: 'warn', detail: 'bundled preset seeding failed' });
      return empty;
    })
    .finally(() => {
      bundledPresetsSeedPromise = null;
    });
  return bundledPresetsSeedPromise;
}

/**
 * Record that a bundled preset was removed by the user, so boot seeding will not resurrect it
 * until the shipped `bundledRev` changes.
 */
export async function markBundledPresetRemoved({ ctx, presetId, logger = null }) {
  const cleanId = sanitizePresetId(presetId);
  if (!cleanId) return false;
  const bundled = (await listBundledPresets(logger)).find((p) => p.id === cleanId);
  if (!bundled) return false;
  const state = await readBundledSeedState(ctx, logger);
  state.presets[cleanId] = {
    ...(state.presets[cleanId] || {}),
    revision: bundled.revision,
    hash: null,
    state: 'removed',
    name: bundled.name,
    removedAt: new Date().toISOString(),
    removedRev: bundled.revision,
  };
  await writeBundledSeedState(ctx, state, logger);
  return true;
}

// ---------------- Live Cordis `agentPresets` Registration ----------------

let cachedJsYaml = undefined;
let cachedYamlV2 = undefined;

function collectYamlResolutionBases(ctx) {
  const bases = [];
  const pushBase = (b) => {
    if (typeof b === 'string' && b && !bases.includes(b)) bases.push(b);
  };
  pushBase(safeGetCtxService(ctx, 'agentPresets')?.owner?.baseUrl);
  pushBase(safeGetCtxService(ctx, 'settings')?.ownerContext?.baseUrl);
  pushBase(safeGetCtxService(ctx, 'pluginManager')?.ownerContext?.baseUrl);
  const profileDir = safeGetCtxService(ctx, 'profileContext')?.dir;
  if (typeof profileDir === 'string' && profileDir) {
    pushBase(join(profileDir, 'package.json'));
  }
  pushBase(import.meta.url);
  pushBase(join(process.cwd(), 'package.json'));
  const dshSlotPkg = '/opt/dsh-slots/current/package.json';
  if (existsSync(dshSlotPkg)) pushBase(dshSlotPkg);

  // Under pnpm's strict non-hoisted node_modules on macOS/Windows/Linux PCs, `yaml` lives inside
  // official `@deepseek-ai/*` package virtual-store directories rather than the user profile root.
  // Hop once through those official DSH packages to reach their direct `yaml` / `js-yaml` deps.
  const anchorPkgs = [
    '@deepseek-ai/cordis-plugin-include/package.json',
    '@deepseek-ai/dsh-agent-preset-registry/package.json',
    '@deepseek-ai/dsh-settings/package.json',
    '@deepseek-ai/dsh-plugin-manager/package.json',
    '@deepseek-ai/dsh-app-boot/package.json',
    '@deepseek-ai/dsh/package.json',
  ];
  for (const base of [...bases]) {
    try {
      const req = createRequire(base);
      for (const pkgSpec of anchorPkgs) {
        try {
          pushBase(req.resolve(pkgSpec));
        } catch {
          // try next anchor
        }
      }
    } catch {
      // ignore invalid base
    }
  }
  return bases;
}

function loadJsYaml(ctx) {
  if (process.env.GB_JS_YAML_DISABLED === '1') return null;
  if (cachedJsYaml !== undefined && cachedJsYaml !== null) return cachedJsYaml;
  for (const base of collectYamlResolutionBases(ctx)) {
    try {
      const req = createRequire(base);
      const mod = req('js-yaml');
      if (mod && typeof mod.load === 'function' && typeof mod.Type === 'function') {
        cachedJsYaml = mod;
        return mod;
      }
    } catch (err) {
      ignoreCleanupError(err);
    }
  }
  cachedJsYaml = null;
  return null;
}

function loadYamlV2(ctx) {
  if (process.env.GB_JS_YAML_DISABLED === '1') return null;
  if (cachedYamlV2 !== undefined && cachedYamlV2 !== null) return cachedYamlV2;
  for (const base of collectYamlResolutionBases(ctx)) {
    try {
      const req = createRequire(base);
      const mod = req('yaml');
      if (mod && typeof mod.parse === 'function') {
        cachedYamlV2 = mod;
        return mod;
      }
    } catch (err) {
      ignoreCleanupError(err);
    }
  }
  cachedYamlV2 = null;
  return null;
}

/**
 * Record that a bundled preset was modified or replaced by the user, so future boots
 * never overwrite the user's customized version with the stock bundled payload.
 */
async function markBundledPresetUserModified({ ctx, presetId, patchYaml, logger = null }) {
  const cleanId = sanitizePresetId(presetId);
  if (!cleanId) return false;
  const bundled = (await listBundledPresets(logger)).find((p) => p.id === cleanId);
  if (!bundled) return false;
  const localHash = sha256OfText(patchYaml);
  if (localHash === bundled.contentHash) return false;
  const state = await readBundledSeedState(ctx, logger);
  state.presets[cleanId] = {
    ...(state.presets[cleanId] || {}),
    revision: bundled.revision,
    hash: null,
    userHash: localHash,
    state: 'kept-local',
    name: bundled.name,
    checkedAt: new Date().toISOString(),
    removedAt: null,
    removedRev: null,
  };
  await writeBundledSeedState(ctx, state, logger);
  return true;
}

/**
 * Safely evaluate simple platform/boolean Cordis `!!js` expressions without ever invoking `eval()`.
 * Returns `undefined` for complex expressions (e.g. `process.getBuiltinModule(...)` or `ctx.get(...)`)
 * so callers preserve `{ __jsExpr }` for Cordis's native loader evaluator!
 */
function evaluateSafeCordisJsExpr(rawExpr) {
  const expr = String(rawExpr || '').trim();
  if (expr === 'true') return true;
  if (expr === 'false') return false;
  const platEq = /^process\.platform\s*(===|==|!==|!=)\s*['"]([a-z0-9_-]+)['"]$/.exec(expr);
  if (platEq) {
    const op = platEq[1];
    const target = platEq[2];
    return (op === '===' || op === '==')
      ? process.platform === target
      : process.platform !== target;
  }
  return undefined;
}

/**
 * Parse a `cordis.patch.yml` (preserving `!!js` / `!!js/expr` as native Cordis `{ __jsExpr }`
 * nodes so `EntryTree` evaluates `process.getBuiltinModule(...)`, `ctx.get(...)`, and platform
 * expressions identically to built-in DSH presets) into a live `agentPresets.register(def)` payload.
 */
export function parsePresetDefinitionForLiveRegister(patchYaml, ctx = null) {
  const makeJsExpr = (data) => {
    const raw = String(data ?? '');
    const evaluated = evaluateSafeCordisJsExpr(raw);
    return evaluated !== undefined ? evaluated : { __jsExpr: raw };
  };
  let doc = undefined;
  const jsYaml = loadJsYaml(ctx);
  if (jsYaml) {
    try {
      const jsTagType = new jsYaml.Type('tag:yaml.org,2002:js', {
        kind: 'scalar',
        construct: makeJsExpr,
      });
      const jsExprTagType = new jsYaml.Type('tag:yaml.org,2002:js/expr', {
        kind: 'scalar',
        construct: makeJsExpr,
      });
      const schema = jsYaml.DEFAULT_SCHEMA.extend([jsTagType, jsExprTagType]);
      doc = jsYaml.load(String(patchYaml || ''), { schema });
    } catch (err) {
      logSuppressed(ctx?.logger, 'preset-manager', err, { level: 'debug', detail: 'js-yaml parse for live preset registration failed' });
    }
  }
  if (doc === undefined) {
    const yamlV2 = loadYamlV2(ctx);
    if (yamlV2) {
      try {
        const customTags = [
          { tag: 'tag:yaml.org,2002:js', resolve: (str) => makeJsExpr(str) },
          { tag: 'tag:yaml.org,2002:js/expr', resolve: (str) => makeJsExpr(str) },
          { tag: '!js', resolve: (str) => makeJsExpr(str) },
        ];
        doc = yamlV2.parse(String(patchYaml || ''), { customTags });
      } catch (err) {
        logSuppressed(ctx?.logger, 'preset-manager', err, { level: 'debug', detail: 'yaml v2 parse for live preset registration failed' });
      }
    }
  }
  if (doc === undefined) return null;
  try {
    const findPresetConfig = (node) => {
      if (!node || typeof node !== 'object') return null;
      if (Array.isArray(node)) {
        for (const item of node) {
          const hit = findPresetConfig(item);
          if (hit) return hit;
        }
        return null;
      }
      if (Array.isArray(node.insert)) {
        const hit = findPresetConfig(node.insert);
        if (hit) return hit;
      }
      if (node.name === '@deepseek-ai/dsh-agent-preset' && node.config && typeof node.config === 'object') {
        return node.config;
      }
      if (typeof node.id === 'string' && Array.isArray(node.plugins)) {
        return node;
      }
      return null;
    };

    const cfg = findPresetConfig(doc);
    if (!cfg || typeof cfg.id !== 'string' || !cfg.id.trim() || !Array.isArray(cfg.plugins)) {
      return null;
    }
    return normalizePresetDefinitionForCompatibility({
      id: cfg.id.trim(),
      name: typeof cfg.name === 'string' && cfg.name.trim() ? cfg.name.trim() : cfg.id.trim(),
      description: typeof cfg.description === 'string' ? cfg.description : '',
      order: Number.isFinite(Number(cfg.order)) ? Number(cfg.order) : 50,
      plugins: cfg.plugins,
    });
  } catch (err) {
    logSuppressed(ctx?.logger, 'preset-manager', err, { level: 'debug', detail: 'preset definition extraction failed' });
    return null;
  }
}

export async function unregisterLocalPresetLive(presetId) {
  const disposer = livePresetDisposers.get(presetId);
  if (typeof disposer !== 'function') return false;
  livePresetDisposers.delete(presetId);
  try {
    await Promise.resolve(disposer());
    return true;
  } catch (err) {
    ignoreCleanupError(err);
    return false;
  }
}

let liveLocalPresetsSynced = false;
let liveLocalPresetsSyncPromise = null;
let hostLoaderSettled = false;
let hostLoaderSettledPromise = null;

export async function disposeAllLiveLocalPresets() {
  const ids = [...livePresetDisposers.keys()];
  liveLocalPresetsSynced = false;
  liveLocalPresetsSyncPromise = null;
  bundledPresetsSeeded = false;
  bundledPresetsSeedPromise = null;
  hostLoaderSettled = false;
  hostLoaderSettledPromise = null;
  bundledPresetsCache.clear();
  localBundlesCache.clear();
  for (const id of ids) {
    await unregisterLocalPresetLive(id);
  }
}

/**
 * Wait once per process lifecycle for DSH's root Cordis Loader (`ctx.loader.await()`) to finish
 * mounting built-in presets (`standard`, `minimal`) and `agents`/`agent-loop` services.
 * Safe to invoke from HTTP route handlers (NEVER call synchronously from inside a Cordis `apply()`).
 */
export async function ensureHostLoaderSettled(ctx, { timeoutMs = 4000, logger = null } = {}) {
  if (hostLoaderSettled || !ctx) return true;
  const loader = safeGetCtxService(ctx, 'loader');
  if (!loader || typeof loader.await !== 'function') {
    hostLoaderSettled = true;
    return true;
  }
  if (hostLoaderSettledPromise) return hostLoaderSettledPromise;
  let timer = null;
  hostLoaderSettledPromise = Promise.race([
    Promise.resolve(loader.await()).then(() => {
      hostLoaderSettled = true;
      return true;
    }),
    new Promise((resolve) => {
      timer = setTimeout(() => resolve(false), timeoutMs);
      timer.unref?.();
    }),
  ])
    .catch((err) => {
      logSuppressed(logger ?? ctx?.logger, 'preset-manager', err, { level: 'debug', detail: 'loader.await() failed during preset readiness check' });
      return false;
    })
    .finally(() => {
      if (timer) clearTimeout(timer);
      hostLoaderSettledPromise = null;
    });
  return hostLoaderSettledPromise;
}

/**
 * Full readiness barrier for preset/session routes: waits for built-in DSH presets & agent services
 * to finish mounting, seeds bundled GrassBag presets, and live-registers all local presets on disk.
 * Becomes a 0ms instant no-op once all three steps have succeeded in the current runtime process.
 */
export async function ensurePresetsReady({ ctx, gateway = null, hub = null, peer = null, logger = null } = {}) {
  const log = logger ?? ctx?.logger ?? null;
  if (hostLoaderSettled && bundledPresetsSeeded && liveLocalPresetsSynced) return;
  // Overlap immutable bundled-preset + local-preset disk reads with DSH root loader settle.
  const prewarmDisk = (!bundledPresetsSeeded || !liveLocalPresetsSynced) && ctx
    ? Promise.all([
        listBundledPresets(log).catch(() => []),
        scanLocalPresetBundles(getPresetsRoot(ctx), log).catch(() => []),
      ])
    : null;
  await ensureHostLoaderSettled(ctx, { logger: log });
  if (prewarmDisk) await prewarmDisk;
  await ensureBundledPresetsSeeded({ ctx, gateway, hub, peer, logger: log }).catch((err) => {
    logSuppressed(log, 'preset-manager', err, { level: 'debug', detail: 'ensurePresetsReady bundled seeding failed' });
  });
  await ensureLiveLocalPresetsSynced(ctx, log).catch((err) => {
    logSuppressed(log, 'preset-manager', err, { level: 'debug', detail: 'ensurePresetsReady local live sync failed' });
  });
}

export async function registerLocalPresetLive(ctx, presetId, patchYaml, logger = null, precomputedDefinition = null) {
  const agentPresets = safeGetCtxService(ctx, 'agentPresets');
  if (!agentPresets || typeof agentPresets.register !== 'function') {
    return { registered: false, reason: 'service-unavailable' };
  }
  const definition = precomputedDefinition
    ? normalizePresetDefinitionForCompatibility(structuredClone(precomputedDefinition))
    : parsePresetDefinitionForLiveRegister(patchYaml, ctx);
  if (!definition) {
    return { registered: false, reason: 'parse-unavailable' };
  }
  definition.id = presetId;

  // Dispose any prior GrassBag-owned live handle for this preset before re-registering
  await unregisterLocalPresetLive(presetId);

  // If still registered by a non-GrassBag / legacy DSH bundle (not owned by our live disposer),
  // do NOT falsely report `registered: true` — let caller fall back to bundle update + restartRequired.
  if (agentPresets.definitions && typeof agentPresets.definitions.has === 'function' && agentPresets.definitions.has(presetId)) {
    return { registered: false, reason: 'registered-by-bundle', alreadyRegisteredByBundle: true };
  }

  try {
    // Prefer registering via `agentPresets.owner` so `record.context.baseUrl` resolves
    // `@deepseek-ai/dsh-*` plugins cleanly inside both Android slots & Desktop `app.asar`.
    const ownerSvc = agentPresets.owner && typeof agentPresets.owner.get === 'function'
      ? agentPresets.owner.get('agentPresets')
      : null;
    const registrar = (ownerSvc && typeof ownerSvc.register === 'function') ? ownerSvc : agentPresets;
    const unregister = await registrar.register(definition);
    if (typeof unregister === 'function') {
      livePresetDisposers.set(presetId, unregister);
    }
    return { registered: true };
  } catch (err) {
    logSuppressed(logger ?? ctx?.logger, 'preset-manager', err, { level: 'warn', detail: `live agentPresets.register(${presetId}) failed` });
    return { registered: false, reason: String(err?.message || err) };
  }
}

/**
 * Boot-time sync: register all GrassBag local presets on disk into live `ctx.agentPresets`
 * so locally imported presets work immediately on every start (even offline / without pnpm).
 */
export async function syncLiveLocalPresets(ctx, logger = null) {
  const log = logger ?? ctx?.logger ?? null;
  // Seed bundled (built-in) presets first so a freshly updated app can use them immediately,
  // even if the preset list is never opened in this process.
  await ensureBundledPresetsSeeded({ ctx, logger: log }).catch((err) => {
    logSuppressed(log, 'preset-manager', err, { level: 'debug', detail: 'bundled preset seeding before live sync failed' });
  });
  const localBundles = await scanLocalPresetBundles(getPresetsRoot(ctx), log);
  let count = 0;
  for (const local of localBundles) {
    if (!local.rawPatchYaml) continue;
    // Already registered by the seeding pass above — do not churn the live handle.
    if (livePresetDisposers.has(local.id)) {
      count++;
      continue;
    }
    const res = await registerLocalPresetLive(ctx, local.id, local.rawPatchYaml, log);
    if (res.registered || res.alreadyRegisteredByBundle) count++;
  }
  liveLocalPresetsSynced = true;
  return count;
}

/**
 * Idempotent, coalesced ensure helper so deferred boot registration never races with
 * on-demand `/presets` or `POST /sessions` calls that need local presets immediately.
 */
export async function ensureLiveLocalPresetsSynced(ctx, logger = null) {
  if (liveLocalPresetsSynced) return 0;
  if (liveLocalPresetsSyncPromise) return liveLocalPresetsSyncPromise;
  const run = (async () => {
    try {
      return await syncLiveLocalPresets(ctx, logger);
    } finally {
      if (liveLocalPresetsSyncPromise === run) {
        liveLocalPresetsSyncPromise = null;
      }
    }
  })();
  liveLocalPresetsSyncPromise = run;
  return run;
}

export function sanitizePresetId(raw, fallback = 'custom-preset') {
  const rawStr = String(raw || '').trim();
  const cleaned = rawStr
    .toLowerCase()
    .replace(/^preset-/, '')
    .replace(/^grassbag-preset-/, '')
    .replace(/[^a-z0-9_-]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 56);
  if (cleaned && /^[a-z0-9]/.test(cleaned)) return cleaned;
  // Deterministic unique ID for non-ASCII names (e.g. `代码审查.md` vs `翻译助手.md`) so they
  // never collide on the same `custom-preset` ID and silently overwrite each other.
  if (rawStr && fallback === 'custom-preset') {
    return `custom-${sha256OfText(rawStr).slice(0, 8)}`;
  }
  return fallback;
}

export function bundleNameForPresetId(presetId) {
  return `grassbag-preset-${sanitizePresetId(presetId)}`;
}

function unquoteYamlScalar(raw) {
  const s = String(raw ?? '').trim();
  if (!s) return '';
  if (s.startsWith("'") && s.endsWith("'") && s.length >= 2) {
    return s.slice(1, -1).replace(/''/g, "'");
  }
  if (s.startsWith('"') && s.endsWith('"') && s.length >= 2) {
    try {
      return JSON.parse(s);
    } catch (err) {
      ignoreCleanupError(err);
      return s.slice(1, -1);
    }
  }
  return s;
}

function yamlInlineString(value) {
  const s = String(value ?? '').replace(/\r\n/g, '\n');
  if (s.includes('\n')) return JSON.stringify(s);
  if (
    !s ||
    /^\s|\s$/.test(s) ||
    /^(true|false|null|~|yes|no|on|off)$/i.test(s) ||
    /^[+-]?\d+(\.\d+)?$/.test(s) ||
    /[:#{}[\],&*?|>!'"%@`]/.test(s) ||
    s.startsWith('-')
  ) {
    return `'${s.replace(/'/g, "''")}'`;
  }
  return s;
}

function formatYamlBlockScalar(value, indentSpaces) {
  const normalized = String(value ?? '').replace(/\r\n/g, '\n');
  const chomp = normalized.endsWith('\n') ? '|' : '|-';
  const body = normalized.endsWith('\n') ? normalized.slice(0, -1) : normalized;
  const pad = ' '.repeat(indentSpaces);
  const lines = body.split('\n').map((line) => (line.length > 0 ? `${pad}${line}` : ''));
  return `${chomp}\n${lines.join('\n')}`;
}

function indentBlock(text, spaces) {
  const pad = ' '.repeat(spaces);
  return String(text || '')
    .replace(/\r\n/g, '\n')
    .split('\n')
    .map((line) => (line.length > 0 ? `${pad}${line}` : ''))
    .join('\n');
}

// ---------------- Tolerant Cordis Preset YAML Parser ----------------

function countLeadingSpaces(line) {
  let n = 0;
  while (n < line.length && line[n] === ' ') n++;
  return n;
}

function readYamlScalarOrBlock(lines, lineIdx, rawValue) {
  const val = String(rawValue || '').trim();
  const blockMatch = /^([|>])([+-])?(\d+)?(?:\s+#.*)?$/.exec(val);
  if (!blockMatch) {
    return { value: unquoteYamlScalar(val), nextIdx: lineIdx + 1 };
  }
  const style = blockMatch[1];
  const chomp = blockMatch[2] || '';
  const baseIndent = countLeadingSpaces(lines[lineIdx]);
  let contentIndent = blockMatch[3] ? baseIndent + Number(blockMatch[3]) : -1;
  const collected = [];
  let i = lineIdx + 1;
  for (; i < lines.length; i++) {
    const line = lines[i];
    if (line.trim() === '') {
      collected.push('');
      continue;
    }
    const ind = countLeadingSpaces(line);
    if (contentIndent < 0) {
      if (ind <= baseIndent) break;
      contentIndent = ind;
    } else if (ind < contentIndent) {
      break;
    }
    collected.push(line.slice(contentIndent));
  }
  // Remove trailing blank lines for chomp calculation
  let trailingEmpty = 0;
  while (collected.length > 0 && collected[collected.length - 1] === '') {
    collected.pop();
    trailingEmpty++;
  }
  let text;
  if (style === '>') {
    // Folded block scalar: single newlines become spaces, blank lines become newlines
    const out = [];
    for (let k = 0; k < collected.length; k++) {
      const cur = collected[k];
      const prev = k > 0 ? collected[k - 1] : null;
      if (cur === '') {
        out.push('\n');
      } else if (prev === null || prev === '') {
        out.push(cur);
      } else {
        out.push(` ${cur}`);
      }
    }
    text = out.join('');
  } else {
    text = collected.join('\n');
  }
  if (chomp === '+') {
    text += '\n'.repeat(1 + trailingEmpty);
  } else if (chomp === '') {
    if (text.length > 0) text += '\n';
  }
  return { value: text, nextIdx: i };
}

/**
 * Detect whether YAML text is a raw child plugin entry list (the exact format returned by
 * upstream DSH `agentPresets/read`, i.e. `dump(plugins, { schema: entryListSchema })`):
 * top-level sequence items (`- id: ...` / `- name: ...`) without `- insert:` or `plugins:` wrapper.
 */
function isRawPluginEntryListYaml(yamlText) {
  const text = String(yamlText || '').replace(/\r\n/g, '\n');
  if (/^\s*-\s+insert:\s*$/m.test(text)) return false;
  if (/name:\s*['"]?@deepseek-ai\/dsh-agent-preset['"]?/.test(text)) return false;
  if (/^\s*plugins:\s*$/m.test(text)) return false;
  const firstContentLine = text
    .split('\n')
    .map((l) => l.trim())
    .find((l) => l && !l.startsWith('#'));
  if (!firstContentLine || !firstContentLine.startsWith('- ')) return false;
  return /^\s*(?:-\s+)?name:\s*\S+/m.test(text);
}

/**
 * Tolerantly extracts preset metadata (`id`, `name`, `description`, `order`, `personaPrefix`,
 * `personaSuffix`, `plugins`, `hasAgentPresetRow`, `isCordisInsert`) from any Cordis patch YAML,
 * raw preset YAML, or upstream `agentPresets/read` child plugin entry-list YAML, WITHOUT choking
 * on Cordis `!!js` tags!
 */
export function parsePresetYamlMeta(yamlText) {
  const text = String(yamlText || '').replace(/\r\n/g, '\n');
  const lines = text.split('\n');
  const hasJsTags = /!!js\b/.test(text);
  const hasAgentPresetRow = /name:\s*['"]?@deepseek-ai\/dsh-agent-preset['"]?/.test(text);
  const isCordisInsert = /^\s*-\s+insert:\s*$/m.test(text);
  const rawEntryList = isRawPluginEntryListYaml(text);

  let presetConfigIndent = -1;
  let presetRowFound = false;
  let id = null;
  let name = null;
  let description = null;
  let order = null;
  let personaPrefix = null;
  let personaSuffix = null;
  const plugins = [];

  // Locate `config:` block of `@deepseek-ai/dsh-agent-preset` if present; otherwise scan top-level
  let scanStart = 0;
  if (hasAgentPresetRow) {
    for (let i = 0; i < lines.length; i++) {
      if (/name:\s*['"]?@deepseek-ai\/dsh-agent-preset['"]?/.test(lines[i])) {
        presetRowFound = true;
        const rowFieldIndent = countLeadingSpaces(lines[i]);
        for (let j = i + 1; j < lines.length; j++) {
          const trimmed = lines[j].trim();
          if (!trimmed || trimmed.startsWith('#')) continue;
          const ind = countLeadingSpaces(lines[j]);
          if (ind < rowFieldIndent) break;
          if (/^config:\s*$/.test(trimmed)) {
            presetConfigIndent = ind;
            scanStart = j + 1;
            break;
          }
        }
        break;
      }
    }
  }

  let fieldIndent = -1;
  let inPluginsMode = rawEntryList;
  let inPluginsIndent = -1;

  for (let i = scanStart; i < lines.length; i++) {
    const line = lines[i];
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith('#')) continue;
    const ind = countLeadingSpaces(line);
    if (presetConfigIndent >= 0 && ind <= presetConfigIndent) break;

    if (inPluginsMode && inPluginsIndent >= 0 && ind <= inPluginsIndent && !trimmed.startsWith('-')) {
      inPluginsMode = false;
      inPluginsIndent = -1;
    }

    if (!inPluginsMode) {
      if (fieldIndent < 0) fieldIndent = ind;
      if (ind === fieldIndent) {
        const kv = /^([a-zA-Z0-9_-]+):\s*(.*)$/.exec(trimmed);
        if (kv) {
          const key = kv[1];
          const val = kv[2];
          if (key === 'plugins') {
            inPluginsMode = true;
            inPluginsIndent = ind;
            continue;
          }
          const read = readYamlScalarOrBlock(lines, i, val);
          if (key === 'id' && !id) id = read.value.trim();
          else if (key === 'name' && !name) name = read.value.trim();
          else if (key === 'description' && description === null) description = read.value.trim();
          else if (key === 'order' && order === null) {
            const num = Number(read.value.trim());
            if (Number.isFinite(num)) order = num;
          } else if ((key === 'prefix' || key === 'prompt' || key === 'systemPrompt' || key === 'personaPrefix') && personaPrefix === null) {
            personaPrefix = read.value;
          } else if (key === 'suffix' && personaSuffix === null) {
            personaSuffix = read.value;
          }
          i = read.nextIdx - 1;
        }
      }
    } else {
      // Inside `plugins:` block — extract plugin entries and persona config
      const itemMatch = /^-\s+([a-zA-Z0-9_-]+):\s*(.*)$/.exec(trimmed);
      if (itemMatch) {
        const itemIndent = ind;
        const entry = {
          id: itemMatch[1] === 'id' ? unquoteYamlScalar(itemMatch[2]) : '',
          name: itemMatch[1] === 'name' ? unquoteYamlScalar(itemMatch[2]) : '',
          disabled: false,
          _indent: itemIndent,
        };
        // Peek lines belonging to this plugin item (direct fields only)
        let isPersona = entry.id === 'persona' || entry.name === '@deepseek-ai/dsh-persona';
        let j = i + 1;
        let inPersonaConfigIndent = -1;
        for (; j < lines.length; j++) {
          const sub = lines[j];
          const subTrim = sub.trim();
          if (!subTrim || subTrim.startsWith('#')) continue;
          const subInd = countLeadingSpaces(sub);
          if (subInd <= itemIndent) break;
          // Stop before nested `cordis:group` child `- id:` items so the outer loop also indexes them
          if (subTrim.startsWith('- ')) break;

          if (inPersonaConfigIndent >= 0 && subInd <= inPersonaConfigIndent) {
            inPersonaConfigIndent = -1;
          }
          const subKv = /^([a-zA-Z0-9_-]+):\s*(.*)$/.exec(subTrim);
          if (!subKv) continue;
          const sk = subKv[1];
          const sv = subKv[2];
          if (inPersonaConfigIndent >= 0) {
            if (sk === 'prefix' && personaPrefix === null) {
              const r = readYamlScalarOrBlock(lines, j, sv);
              personaPrefix = r.value;
              j = r.nextIdx - 1;
            } else if (sk === 'suffix' && personaSuffix === null) {
              const r = readYamlScalarOrBlock(lines, j, sv);
              personaSuffix = r.value;
              j = r.nextIdx - 1;
            }
            continue;
          }
          if (sk === 'id' && !entry.id) entry.id = unquoteYamlScalar(sv);
          else if (sk === 'name' && !entry.name) entry.name = unquoteYamlScalar(sv);
          else if (sk === 'disabled') entry.disabled = sv.trim() === 'true';
          else if (sk === 'config') {
            if (entry.id === 'persona' || entry.name === '@deepseek-ai/dsh-persona') {
              isPersona = true;
              inPersonaConfigIndent = subInd;
            }
          }
          if (entry.id === 'persona' || entry.name === '@deepseek-ai/dsh-persona') {
            isPersona = true;
          }
        }
        if (entry.name && entry.name !== 'cordis:group') {
          plugins.push({
            id: entry.id || entry.name,
            name: entry.name,
            disabled: Boolean(entry.disabled),
          });
        }
        if (isPersona) {
          i = j - 1;
        }
      }
    }
  }

  return {
    id: id || null,
    name: name || null,
    description: description ?? '',
    order: order ?? 50,
    personaPrefix: personaPrefix ?? '',
    personaSuffix: personaSuffix ?? '',
    plugins,
    hasJsTags,
    hasAgentPresetRow: presetRowFound || hasAgentPresetRow,
    isCordisInsert,
  };
}

/**
 * Extract the indented `plugins:` list (excluding persona, which we synthesize cleanly) from a base preset YAML
 * returned by `agentPresets/read` (e.g. `standard`), or fall back to the shared standard plugin tail.
 */
function extractNonPersonaPluginsFromBaseYaml(baseYaml) {
  if (typeof baseYaml !== 'string' || !baseYaml.trim()) return DEFAULT_STANDARD_PLUGINS_TAIL;
  const lines = baseYaml.replace(/\r\n/g, '\n').split('\n');
  let pluginsIdx = -1;
  let pluginsIndent = -1;
  for (let i = 0; i < lines.length; i++) {
    const m = /^(\s*)plugins:\s*$/.exec(lines[i]);
    if (m) {
      pluginsIdx = i;
      pluginsIndent = m[1].length;
      break;
    }
  }
  const startLine = pluginsIdx >= 0 ? pluginsIdx + 1 : (isRawPluginEntryListYaml(baseYaml) ? 0 : -1);
  if (startLine < 0) return DEFAULT_STANDARD_PLUGINS_TAIL;

  // Collect all items under `plugins:` at itemIndent, dropping any `id: persona` / `@deepseek-ai/dsh-persona` item
  let itemIndent = -1;
  const blocks = [];
  let curBlock = null;
  for (let i = startLine; i < lines.length; i++) {
    const line = lines[i];
    const trim = line.trim();
    const ind = countLeadingSpaces(line);
    if (pluginsIndent >= 0 && trim && !trim.startsWith('#') && ind <= pluginsIndent) break;
    if (trim.startsWith('- ')) {
      if (itemIndent < 0) itemIndent = ind;
      if (ind === itemIndent) {
        if (curBlock) blocks.push(curBlock);
        curBlock = [line];
        continue;
      }
    }
    if (curBlock) curBlock.push(line);
  }
  if (curBlock) blocks.push(curBlock);

  const kept = blocks.filter((block) => {
    const { id, name } = parsePluginEntryBlockInfo(block, itemIndent);
    return id !== 'persona' && name !== '@deepseek-ai/dsh-persona';
  });
  if (kept.length === 0) return DEFAULT_STANDARD_PLUGINS_TAIL;

  const shift = 10 - itemIndent;
  return kept
    .map((blk) =>
      blk
        .map((line) => {
          if (!line.trim()) return '';
          if (shift > 0) return ' '.repeat(shift) + line;
          if (shift < 0) return line.slice(Math.min(countLeadingSpaces(line), -shift));
          return line;
        })
        .join('\n'),
    )
    .join('\n');
}

/**
 * Build a valid DSH 0.2.x `cordis.patch.yml` declaring an `@deepseek-ai/dsh-agent-preset` row.
 */
export function buildCordisPresetPatchYaml({
  id,
  name,
  description = '',
  order = 50,
  personaPrefix = '',
  personaSuffix = '',
  basePresetYaml = null,
}) {
  const safeId = sanitizePresetId(id);
  const displayName = String(name || safeId).trim() || safeId;
  const desc = String(description || '').trim();
  const numOrder = Number.isFinite(Number(order)) ? Math.round(Number(order)) : 50;
  const tail = extractNonPersonaPluginsFromBaseYaml(basePresetYaml);

  const lines = [
    '# Generated by GrassBag Local Preset Manager',
    '- insert:',
    `    - id: preset-${safeId}`,
    `      name: '@deepseek-ai/dsh-agent-preset'`,
    '      config:',
    `        id: ${yamlInlineString(safeId)}`,
    `        name: ${yamlInlineString(displayName)}`,
  ];
  if (desc) {
    lines.push(`        description: ${yamlInlineString(desc)}`);
  }
  lines.push(`        order: ${numOrder}`);
  lines.push('        plugins:');

  const hasPrefix = Boolean(String(personaPrefix || '').trim());
  const hasSuffix = Boolean(String(personaSuffix || '').trim());
  lines.push('          - id: persona');
  lines.push(`            name: '@deepseek-ai/dsh-persona'`);
  if (hasPrefix || hasSuffix) {
    lines.push('            config:');
    if (hasPrefix) {
      lines.push(`              prefix: ${formatYamlBlockScalar(personaPrefix, 16)}`);
    }
    if (hasSuffix) {
      lines.push(`              suffix: ${formatYamlBlockScalar(personaSuffix, 16)}`);
    }
  }
  if (tail) {
    lines.push(tail);
  }
  return normalizePresetPatchYamlForCompatibility(`${lines.join('\n')}\n`);
}

/**
 * Wrap raw YAML (e.g. a single preset row or `config` object from `agentPresets/read`) into
 * a valid `- insert:` Cordis patch file while preserving `!!js` tags verbatim.
 */
export function normalizeToCordisPatchYaml(rawYaml, overrides = {}) {
  const text = String(rawYaml || '').replace(/\r\n/g, '\n').trim();
  const meta = parsePresetYamlMeta(text);
  const targetId = sanitizePresetId(overrides.id || meta.id || 'custom-preset');

  if (meta.isCordisInsert && meta.hasAgentPresetRow) {
    // Already a valid Cordis `- insert:` patch — apply any explicit field overrides cleanly
    return applyMetadataOverridesToPatchYaml(text, {
      ...(overrides.id ? { id: targetId } : {}),
      ...(overrides.name !== undefined ? { name: overrides.name } : {}),
      ...(overrides.description !== undefined ? { description: overrides.description } : {}),
      ...(overrides.order !== undefined ? { order: overrides.order } : {}),
      ...(overrides.personaPrefix !== undefined ? { personaPrefix: overrides.personaPrefix } : {}),
      ...(overrides.personaSuffix !== undefined ? { personaSuffix: overrides.personaSuffix } : {}),
    });
  }

  if (meta.hasAgentPresetRow) {
    // Single row or array of rows without `- insert:` wrapper
    const startsWithDash = /^\s*-\s+/.test(text);
    const wrapped = startsWithDash
      ? `- insert:\n${indentBlock(text, 4)}\n`
      : `- insert:\n    - ${text.replace(/\n/g, '\n      ')}\n`;
    return applyMetadataOverridesToPatchYaml(wrapped, overrides);
  }

  // Raw preset config (`id`, `name`, `plugins:`)
  if (/^\s*plugins:\s*$/m.test(text)) {
    const wrapped = [
      '- insert:',
      `    - id: preset-${targetId}`,
      `      name: '@deepseek-ai/dsh-agent-preset'`,
      '      config:',
      indentBlock(text, 8),
      '',
    ].join('\n');
    return applyMetadataOverridesToPatchYaml(wrapped, {
      id: targetId,
      ...(overrides.name !== undefined ? { name: overrides.name } : {}),
      ...(overrides.description !== undefined ? { description: overrides.description } : {}),
      ...(overrides.order !== undefined ? { order: overrides.order } : {}),
      ...(overrides.personaPrefix !== undefined ? { personaPrefix: overrides.personaPrefix } : {}),
      ...(overrides.personaSuffix !== undefined ? { personaSuffix: overrides.personaSuffix } : {}),
    });
  }

  // Raw child plugin entry-list YAML (exact format returned by upstream DSH `agentPresets/read`
  // with all child plugins & `!!js` expressions preserved verbatim!)
  if (isRawPluginEntryListYaml(text)) {
    const displayName = String(overrides.name || meta.name || targetId).trim() || targetId;
    const desc = String(overrides.description ?? meta.description ?? '').trim();
    const numOrder = Number.isFinite(Number(overrides.order ?? meta.order))
      ? Math.round(Number(overrides.order ?? meta.order))
      : 50;
    const headerLines = [
      '- insert:',
      `    - id: preset-${targetId}`,
      `      name: '@deepseek-ai/dsh-agent-preset'`,
      '      config:',
      `        id: ${yamlInlineString(targetId)}`,
      `        name: ${yamlInlineString(displayName)}`,
    ];
    if (desc) {
      headerLines.push(`        description: ${yamlInlineString(desc)}`);
    }
    headerLines.push(`        order: ${numOrder}`);
    headerLines.push('        plugins:');
    headerLines.push(indentBlock(text, 10));
    headerLines.push('');
    const wrapped = headerLines.join('\n');
    if (overrides.personaPrefix !== undefined || overrides.personaSuffix !== undefined) {
      return applyMetadataOverridesToPatchYaml(wrapped, {
        ...(overrides.personaPrefix !== undefined ? { personaPrefix: overrides.personaPrefix } : {}),
        ...(overrides.personaSuffix !== undefined ? { personaSuffix: overrides.personaSuffix } : {}),
      });
    }
    return normalizePresetPatchYamlForCompatibility(wrapped);
  }

  // Simplified YAML containing only metadata + prompt/prefix -> wrap with standard plugin template
  return buildCordisPresetPatchYaml({
    id: targetId,
    name: overrides.name || meta.name || targetId,
    description: overrides.description ?? meta.description ?? '',
    order: overrides.order ?? meta.order ?? 50,
    personaPrefix: overrides.personaPrefix ?? meta.personaPrefix ?? '',
    personaSuffix: overrides.personaSuffix ?? meta.personaSuffix ?? '',
    basePresetYaml: overrides.basePresetYaml || null,
  });
}

/**
 * Surgically update `id`, `name`, `description`, `order`, and/or `persona.config.prefix`
 * inside an existing Cordis patch YAML without touching other plugins or `!!js` tags.
 */
export function applyMetadataOverridesToPatchYaml(patchYaml, overrides = {}) {
  const hasAny =
    overrides.id !== undefined ||
    overrides.name !== undefined ||
    overrides.description !== undefined ||
    overrides.order !== undefined ||
    overrides.personaPrefix !== undefined ||
    overrides.personaSuffix !== undefined;
  if (!hasAny) {
    const withNewline = String(patchYaml || '').endsWith('\n') ? String(patchYaml) : `${patchYaml}\n`;
    return normalizePresetPatchYamlForCompatibility(withNewline);
  }

  const lines = String(patchYaml || '').replace(/\r\n/g, '\n').split('\n');
  let presetRowIdx = -1;
  let presetConfigIdx = -1;
  let presetConfigIndent = -1;

  for (let i = 0; i < lines.length; i++) {
    if (/name:\s*['"]?@deepseek-ai\/dsh-agent-preset['"]?/.test(lines[i])) {
      presetRowIdx = i;
      const rowFieldInd = countLeadingSpaces(lines[i]);
      // Also update the Cordis row `id: preset-<old>` right above or below if `overrides.id` is set
      if (overrides.id) {
        const cleanId = sanitizePresetId(overrides.id);
        for (let k = Math.max(0, i - 3); k < i; k++) {
          if (/^(\s*-\s+)id:\s*/.test(lines[k])) {
            lines[k] = lines[k].replace(/^(\s*-\s+)id:\s*.*$/, `$1id: preset-${cleanId}`);
            break;
          }
        }
      }
      for (let j = i + 1; j < lines.length; j++) {
        const trim = lines[j].trim();
        if (!trim || trim.startsWith('#')) continue;
        const ind = countLeadingSpaces(lines[j]);
        if (ind < rowFieldInd) break;
        if (/^config:\s*$/.test(trim)) {
          presetConfigIdx = j;
          presetConfigIndent = ind;
          break;
        }
      }
      break;
    }
  }

  if (presetRowIdx < 0 || presetConfigIdx < 0) {
    return normalizePresetPatchYamlForCompatibility(`${lines.join('\n')}\n`);
  }

  // Locate config scalar field span (before `plugins:`)
  let fieldIndent = presetConfigIndent + 2;
  let pluginsLineIdx = lines.length;
  for (let i = presetConfigIdx + 1; i < lines.length; i++) {
    const trim = lines[i].trim();
    if (!trim || trim.startsWith('#')) continue;
    const ind = countLeadingSpaces(lines[i]);
    if (ind <= presetConfigIndent) {
      pluginsLineIdx = i;
      break;
    }
    fieldIndent = ind;
    break;
  }
  for (let i = presetConfigIdx + 1; i < lines.length; i++) {
    const trim = lines[i].trim();
    if (!trim || trim.startsWith('#')) continue;
    const ind = countLeadingSpaces(lines[i]);
    if (ind <= presetConfigIndent) {
      pluginsLineIdx = i;
      break;
    }
    if (ind === fieldIndent && /^plugins:\s*$/.test(trim)) {
      pluginsLineIdx = i;
      break;
    }
  }

  const replaceOrInsertScalar = (key, formattedValue) => {
    const pad = ' '.repeat(fieldIndent);
    for (let i = presetConfigIdx + 1; i < pluginsLineIdx; i++) {
      const trim = lines[i].trim();
      if (!trim || trim.startsWith('#')) continue;
      if (countLeadingSpaces(lines[i]) !== fieldIndent) continue;
      const m = /^([a-zA-Z0-9_-]+):\s*(.*)$/.exec(trim);
      if (m && m[1] === key) {
        const { nextIdx } = readYamlScalarOrBlock(lines, i, m[2]);
        const replacement = `${pad}${key}: ${formattedValue}`;
        lines.splice(i, nextIdx - i, replacement);
        pluginsLineIdx += 1 - (nextIdx - i);
        return;
      }
    }
    lines.splice(pluginsLineIdx, 0, `${pad}${key}: ${formattedValue}`);
    pluginsLineIdx += 1;
  };

  if (overrides.id !== undefined) {
    replaceOrInsertScalar('id', yamlInlineString(sanitizePresetId(overrides.id)));
  }
  if (overrides.name !== undefined) {
    replaceOrInsertScalar('name', yamlInlineString(String(overrides.name).trim()));
  }
  if (overrides.description !== undefined) {
    replaceOrInsertScalar('description', yamlInlineString(String(overrides.description).trim()));
  }
  if (overrides.order !== undefined && Number.isFinite(Number(overrides.order))) {
    replaceOrInsertScalar('order', String(Math.round(Number(overrides.order))));
  }

  // Update `@deepseek-ai/dsh-persona` `prefix` / `suffix` if requested
  if (overrides.personaPrefix !== undefined || overrides.personaSuffix !== undefined) {
    let personaStart = -1;
    let personaItemIndent = -1;
    let personaEnd = lines.length;
    for (let i = pluginsLineIdx + 1; i < lines.length; i++) {
      const trim = lines[i].trim();
      if (!trim || trim.startsWith('#')) continue;
      const ind = countLeadingSpaces(lines[i]);
      if (ind <= fieldIndent) break;
      if (trim.startsWith('- ')) {
        if (personaStart >= 0 && ind <= personaItemIndent) {
          personaEnd = i;
          break;
        }
        // Check if this item is persona
        let isHit = /^-\s+id:\s*['"]?persona['"]?\s*$/.test(trim) || /^-\s+name:\s*['"]?@deepseek-ai\/dsh-persona['"]?\s*$/.test(trim);
        if (!isHit) {
          for (let j = i + 1; j < lines.length; j++) {
            const st = lines[j].trim();
            if (!st || st.startsWith('#')) continue;
            if (countLeadingSpaces(lines[j]) <= ind) break;
            if (/^name:\s*['"]?@deepseek-ai\/dsh-persona['"]?\s*$/.test(st)) {
              isHit = true;
              break;
            }
          }
        }
        if (isHit) {
          personaStart = i;
          personaItemIndent = ind;
        }
      }
    }
    if (personaStart >= 0 && personaEnd === lines.length) {
      for (let i = personaStart + 1; i < lines.length; i++) {
        const trim = lines[i].trim();
        if (!trim || trim.startsWith('#')) continue;
        if (countLeadingSpaces(lines[i]) <= personaItemIndent) {
          personaEnd = i;
          break;
        }
      }
    }

    const itemIndent = personaStart >= 0 ? personaItemIndent : fieldIndent + 2;
    const itemPad = ' '.repeat(itemIndent);
    const propPad = ' '.repeat(itemIndent + 2);
    const cfgPad = ' '.repeat(itemIndent + 4);
    const existingMeta = parsePresetYamlMeta(lines.join('\n'));
    const nextPrefix = overrides.personaPrefix !== undefined ? String(overrides.personaPrefix) : existingMeta.personaPrefix;
    const nextSuffix = overrides.personaSuffix !== undefined ? String(overrides.personaSuffix) : existingMeta.personaSuffix;

    const personaLines = [
      `${itemPad}- id: persona`,
      `${propPad}name: '@deepseek-ai/dsh-persona'`,
    ];
    if (nextPrefix.trim() || nextSuffix.trim()) {
      personaLines.push(`${propPad}config:`);
      if (nextPrefix.trim()) {
        personaLines.push(`${cfgPad}prefix: ${formatYamlBlockScalar(nextPrefix, itemIndent + 6)}`);
      }
      if (nextSuffix.trim()) {
        personaLines.push(`${cfgPad}suffix: ${formatYamlBlockScalar(nextSuffix, itemIndent + 6)}`);
      }
    }
    if (personaStart >= 0) {
      lines.splice(personaStart, personaEnd - personaStart, ...personaLines);
    } else if (pluginsLineIdx < lines.length && /^plugins:\s*$/.test(lines[pluginsLineIdx].trim())) {
      lines.splice(pluginsLineIdx + 1, 0, ...personaLines);
    }
  }

  return normalizePresetPatchYamlForCompatibility(`${lines.join('\n').replace(/\n+$/, '')}\n`);
}

// ---------------- Local Bundle Disk & Live Sync ----------------

async function readBasePresetYaml(gateway, peer, basePresetId = 'standard', logger = null) {
  if (!gateway?.has?.('agentPresets/read')) return null;
  try {
    const res = await gateway.call('agentPresets/read', { agentPreset: basePresetId }, { peer });
    if (typeof res?.content === 'string' && res.content.trim()) return res.content;
  } catch (err) {
    logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: `agentPresets/read(${basePresetId}) fallback to default template` });
  }
  return null;
}

export async function scanLocalPresetBundles(rootDir, logger = null, { fresh = false } = {}) {
  const resolvedRoot = resolve(String(rootDir || ''));
  if (!fresh) {
    const cached = localBundlesCache.get(resolvedRoot);
    if (cached && (Date.now() - cached.ts) < LOCAL_BUNDLES_CACHE_TTL_MS) {
      return cached.items;
    }
  }
  let rootReal;
  try {
    const rootStat = await lstat(resolvedRoot);
    if (rootStat.isSymbolicLink() || !rootStat.isDirectory()) {
      logSuppressed(logger, 'preset-manager', new Error('local presets root is symlink or non-directory'), {
        level: 'warn',
        detail: `refusing to scan unsafe local presets root ${resolvedRoot}`,
      });
      return [];
    }
    rootReal = await realpath(resolvedRoot);
  } catch (err) {
    if (err?.code !== 'ENOENT') {
      logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: 'stat grassbag-presets failed' });
    }
    return [];
  }
  let dirents = [];
  try {
    dirents = await readdir(rootReal, { withFileTypes: true });
  } catch (err) {
    if (err?.code !== 'ENOENT') {
      logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: 'readdir grassbag-presets failed' });
    }
    return [];
  }
  const items = await Promise.all(
    dirents.filter((d) => d.isDirectory() && !d.isSymbolicLink()).map(async (d) => {
      const dir = join(rootReal, d.name);
      try {
        const dirStat = await lstat(dir);
        if (dirStat.isSymbolicLink() || !dirStat.isDirectory()) return null;
        const dirReal = await realpath(dir);
        if (!isStrictlyInsideRoot(rootReal, dirReal)) return null;
        const pkgPath = join(dirReal, 'package.json');
        const pkg = JSON.parse(await readFileContainedNoFollow(dirReal, pkgPath, { maxBytes: MAX_LOCAL_PRESET_FILE_BYTES }));
        const patchRel = String(pkg?.dsh?.bundle?.patch || './cordis.patch.yml').replace(/^\.\//, '');
        const patchPath = resolve(dirReal, patchRel);
        if (!isStrictlyInsideRoot(dirReal, patchPath)) return null;
        let patchYaml = '';
        try {
          // Read the on-disk patch verbatim: the raw content hash must stay stable for the
          // bundled-preset upgrade detector. 0.4 compatibility normalization happens at
          // registration time (`registerLocalPresetLive`) and at write time, never here.
          patchYaml = await readFileContainedNoFollow(dirReal, patchPath, { maxBytes: MAX_LOCAL_PRESET_FILE_BYTES });
        } catch (patchErr) {
          if (patchErr?.code !== 'ENOENT') throw patchErr;
        }
        const meta = parsePresetYamlMeta(patchYaml);
        const id = sanitizePresetId(pkg?.grassbagPreset?.id || meta.id || d.name);
        return {
          id,
          dir: dirReal,
          bundleName: String(pkg.name || bundleNameForPresetId(id)),
          version: String(pkg.version || '1.0.0'),
          name: meta.name || pkg?.grassbagPreset?.name || id,
          description: meta.description || pkg.description || '',
          order: meta.order,
          personaPrefix: meta.personaPrefix,
          personaSuffix: meta.personaSuffix,
          plugins: meta.plugins,
          rawPatchYaml: patchYaml,
          grassbagPreset: pkg.grassbagPreset || { id, managedBy: 'grassbag' },
        };
      } catch (err) {
        if (err?.code === 'ENOENT') return null;
        logSuppressed(logger, 'preset-manager', err, { level: 'warn', detail: `failed to read local preset ${d.name}` });
        return null;
      }
    }),
  );
  const result = items.filter(Boolean);
  localBundlesCache.set(resolvedRoot, { ts: Date.now(), items: result });
  return result;
}

function buildBundlePackageJson({ presetId, bundleName, name, description, patchRel = './cordis.patch.yml', importMeta = {} }) {
  return {
    name: bundleName || bundleNameForPresetId(presetId),
    version: '1.0.0',
    description: description || `${name || presetId} agent preset (managed by GrassBag)`,
    exports: {
      './package.json': './package.json',
      './cordis.patch.yml': './cordis.patch.yml',
    },
    files: [
      'cordis.patch.yml',
      'prompt-inject.md',
      'README.md',
    ],
    dsh: {
      bundle: {
        patch: patchRel,
      },
      meta: {
        title: {
          zh: name || presetId,
          en: name || presetId,
        },
        description: {
          zh: description || 'GrassBag 本地导入/管理的智能体预设',
          en: description || 'Local agent preset managed by GrassBag',
        },
      },
    },
    grassbagPreset: {
      ...importMeta,
      id: presetId,
      name: name || presetId,
      managedBy: 'grassbag',
      updatedAt: new Date().toISOString(),
    },
  };
}

async function materializeAndInstallPreset({
  ctx,
  gateway,
  hub,
  peer,
  presetId,
  bundleName,
  name,
  description,
  patchYaml,
  liveDefinition = null,
  extraFiles = [],
  importMeta = {},
  setAsDefault = false,
}) {
  const logger = ctx?.logger;
  const rootDir = resolve(getPresetsRoot(ctx));
  try {
    const rootStat = await lstat(rootDir);
    if (rootStat.isSymbolicLink() || !rootStat.isDirectory()) {
      throw new GbridgeError(400, 'gbridge/unsafe_path', 'presets root directory is a symlink or non-directory');
    }
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
    await mkdir(rootDir, { recursive: true });
    const createdStat = await lstat(rootDir);
    if (createdStat.isSymbolicLink() || !createdStat.isDirectory()) {
      throw new GbridgeError(400, 'gbridge/unsafe_path', 'presets root directory is a symlink or non-directory');
    }
  }
  const rootReal = await realpath(rootDir);
  const targetDir = join(rootReal, presetId);
  if (!isStrictlyInsideRoot(rootReal, targetDir)) {
    throw new GbridgeError(400, 'gbridge/unsafe_path', `unsafe preset target dir: ${presetId}`);
  }
  const stagingDir = await mkdtemp(join(rootReal, `.stage-${presetId}-`));

  try {
    const pkg = buildBundlePackageJson({
      presetId,
      bundleName,
      name,
      description,
      patchRel: './cordis.patch.yml',
      importMeta,
    });
    await writeFile(join(stagingDir, 'package.json'), `${JSON.stringify(pkg, null, 2)}\n`, 'utf8');
    await writeFile(join(stagingDir, 'cordis.patch.yml'), patchYaml, 'utf8');

    const resolvedStaging = resolve(stagingDir);
    const seenLowerFiles = new Set(RESERVED_PRESET_BUNDLE_FILES);
    const seenLowerDirs = new Set();
    for (const extra of extraFiles) {
      const cleanRel = String(extra?.path || '')
        .replace(/\\/g, '/')
        .replace(/^\/+/, '');
      if (!isSafePresetExtraRelPath(cleanRel)) continue;
      const lowerRel = cleanRel.toLowerCase();
      if (RESERVED_PRESET_BUNDLE_FILES.has(lowerRel)) continue;
      if (seenLowerFiles.has(lowerRel) || seenLowerDirs.has(lowerRel)) continue;
      const segments = lowerRel.split('/');
      let hasCollision = false;
      let dirPrefix = '';
      for (let i = 0; i < segments.length - 1; i++) {
        dirPrefix = dirPrefix ? `${dirPrefix}/${segments[i]}` : segments[i];
        if (seenLowerFiles.has(dirPrefix)) {
          hasCollision = true;
          break;
        }
      }
      if (hasCollision) continue;
      const dest = resolve(resolvedStaging, cleanRel);
      if (!dest.startsWith(`${resolvedStaging}${sep}`)) continue;
      await mkdir(dirname(dest), { recursive: true });
      await writeFile(dest, extra.content);
      seenLowerFiles.add(lowerRel);
      dirPrefix = '';
      for (let i = 0; i < segments.length - 1; i++) {
        dirPrefix = dirPrefix ? `${dirPrefix}/${segments[i]}` : segments[i];
        seenLowerDirs.add(dirPrefix);
      }
    }

    // Swap stagingDir into targetDir atomically on the shared presets root filesystem.
    let hasExistingTarget = false;
    try {
      const targetStat = await lstat(targetDir);
      if (targetStat.isSymbolicLink() || !targetStat.isDirectory()) {
        throw new GbridgeError(400, 'gbridge/unsafe_path', `refusing to overwrite symlink or non-directory preset target: ${presetId}`);
      }
      hasExistingTarget = true;
    } catch (err) {
      if (err?.code !== 'ENOENT') throw err;
    }
    const backupDir = `${targetDir}.bak-${process.pid}-${randomBytes(6).toString('hex')}`;
    let movedOldToBackup = false;
    if (hasExistingTarget) {
      try {
        await rename(targetDir, backupDir);
        movedOldToBackup = true;
      } catch {
        await rm(targetDir, { recursive: true, force: true });
      }
    }
    try {
      await rename(stagingDir, targetDir);
    } catch (swapErr) {
      if (movedOldToBackup && !existsSync(targetDir)) {
        await rename(backupDir, targetDir).catch(ignoreCleanupError);
      }
      throw swapErr;
    }
    if (movedOldToBackup) {
      await rm(backupDir, { recursive: true, force: true }).catch(ignoreCleanupError);
    }
  } finally {
    await rm(stagingDir, { recursive: true, force: true }).catch(ignoreCleanupError);
  }
  invalidateLocalPresetBundlesCache(rootDir);

  // 1) Fast, offline, zero-restart live registration via Cordis `agentPresets.register`
  const effectiveBundleName = bundleName || bundleNameForPresetId(presetId);
  const liveReg = await registerLocalPresetLive(ctx, presetId, patchYaml, logger, liveDefinition);

  // 2) Fallback: install bundle via DSH `pluginManager/installBundle` when live registration is unavailable
  let installResult = null;
  let installError = null;
  if (!liveReg.registered && gateway?.has?.('pluginManager/installBundle')) {
    try {
      const bundles = gateway.has('pluginManager/listBundles')
        ? await gateway.call('pluginManager/listBundles', {}, { peer }).catch(() => [])
        : [];
      const existingBundle = Array.isArray(bundles)
        ? bundles.find((b) => String(b?.name || '') === effectiveBundleName)
        : null;
      if (existingBundle && gateway.has('pluginManager/removeBundle') && existingBundle.removable !== false) {
        await gateway.call('pluginManager/removeBundle', { name: effectiveBundleName }, { peer }).catch((err) => {
          logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: `removeBundle before reinstall (${effectiveBundleName})` });
        });
      }
      installResult = await gateway.call('pluginManager/installBundle', {
        spec: targetDir,
        options: { enabled: true },
      }, { peer });
      if (installResult?.application === 'failed' || installResult?.application === 'cancelled') {
        const msg = installResult?.error?.message || installResult?.error?.code || `installBundle ${installResult.application}`;
        installError = new Error(String(msg));
      }
    } catch (err) {
      installError = err;
      logSuppressed(logger, 'preset-manager', err, { level: 'warn', detail: `pluginManager/installBundle failed for ${presetId}` });
    }
  }

  // Check whether the preset is immediately visible in live `agentPresets/list`
  const application = liveReg.registered ? 'applied' : String(installResult?.application || '');
  let liveVisible = Boolean(liveReg.registered) || application === 'applied';
  if (!liveVisible && gateway?.has?.('agentPresets/list')) {
    try {
      const listRes = await gateway.call('agentPresets/list', {}, { peer });
      const items = Array.isArray(listRes) ? listRes : (listRes?.presets ?? []);
      const inRoster = items.some((p) => String(p?.id || '') === presetId);
      // If an older bundle revision is still mounted without HMR reload, mark restartRequired
      // only when `installBundle` explicitly reported `restart-required` or could not run.
      liveVisible = inRoster && !(liveReg.alreadyRegisteredByBundle && application !== 'applied');
    } catch (err) {
      logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: 'post-install agentPresets/list check failed' });
    }
  }

  const restartRequired = !liveVisible && !installError && (
    application === 'restart-required' ||
    (Boolean(installResult) && application !== 'failed' && application !== 'cancelled') ||
    Boolean(liveReg.alreadyRegisteredByBundle)
  );

  // Optional: set as global default preset
  let defaultApplied = false;
  if (setAsDefault && (gateway?.has?.('settings/update') || gateway?.has?.('settings/mutate'))) {
    try {
      await writeSettingsPatch(gateway, 'agent-preset-registry', { selectedDefault: presetId }, { peer });
      defaultApplied = true;
    } catch (err) {
      logSuppressed(logger, 'preset-manager', err, { level: 'warn', detail: `failed to set selectedDefault=${presetId}` });
    }
  }

  if (hub && typeof hub.publish === 'function') {
    hub.publish('host', 'presets.changed', {
      action: 'upsert',
      presetId,
      bundleName: effectiveBundleName,
      restartRequired,
    });
  }

  const parsed = parsePresetYamlMeta(patchYaml);
  return {
    preset: {
      id: presetId,
      name: parsed.name || name || presetId,
      description: parsed.description || description || '',
      order: parsed.order,
      bundleName: effectiveBundleName,
      source: 'local',
      managedByGrassbag: true,
      editable: true,
      removable: true,
      enabled: true,
      isDefault: defaultApplied,
      pendingRestart: restartRequired,
      pluginCount: parsed.plugins.length,
      hasPersona: Boolean(parsed.personaPrefix.trim()),
    },
    bundleDir: targetDir,
    bundleName: effectiveBundleName,
    application: application || (liveVisible ? 'applied' : 'stored'),
    liveVisible,
    restartRequired,
    defaultApplied,
    installWarning: installError ? String(installError.message || installError) : null,
  };
}

// ---------------- Archive Unpacking & Format Detection ----------------

function stripCommonArchivePrefix(paths) {
  if (paths.length === 0) return '';
  const firstSegs = paths.map((p) => p.split('/')[0]);
  const candidate = firstSegs[0];
  if (!candidate) return '';
  const allMatch = paths.every((p) => p.startsWith(`${candidate}/`));
  return allMatch ? `${candidate}/` : '';
}

function deriveNameFromMarkdown(mdText, fallbackName) {
  const lines = String(mdText || '').split('\n');
  for (const line of lines.slice(0, 12)) {
    const m = /^#\s+(.+)$/.exec(line.trim());
    if (m && m[1].trim()) return m[1].trim().slice(0, 64);
  }
  return fallbackName;
}

function parseDefaultOptionalYaml(text) {
  const m = /selectedDefault:\s*([^\s#]+)/.exec(String(text || ''));
  return m ? unquoteYamlScalar(m[1]) : null;
}

/**
 * Import a preset from a local file payload (`.zip`, `.tgz`/`.tar.gz`, `.yml`/`.yaml`, `.json`, `.md`/`.txt`).
 */
export async function importPresetPackage({ ctx, gateway, hub, peer, body }) {
  const filename = String(body.filename || body.name || 'preset.yml').trim();
  const ext = extname(filename).toLowerCase();
  const lowerFilename = filename.toLowerCase();
  const overwrite = body.overwrite !== false; // default true for local re-import convenience
  const explicitSetDefault = typeof body.setAsDefault === 'boolean' ? body.setAsDefault : null;
  const overrideId = typeof body.presetId === 'string' && body.presetId.trim() ? sanitizePresetId(body.presetId) : null;
  const overrideName = typeof body.displayName === 'string' && body.displayName.trim()
    ? body.displayName.trim()
    : (typeof body.presetName === 'string' && body.presetName.trim() ? body.presetName.trim() : undefined);
  const overrideDesc = typeof body.description === 'string' ? body.description.trim() : undefined;
  const basePreset = typeof body.basePreset === 'string' && body.basePreset.trim() ? body.basePreset.trim() : 'standard';

  let rawBuffer = null;
  if (typeof body.dataBase64 === 'string' && body.dataBase64.trim()) {
    const cleaned = body.dataBase64.replace(/^data:[^;]+;base64,/, '').trim();
    rawBuffer = Buffer.from(cleaned, 'base64');
  } else if (typeof body.content === 'string') {
    rawBuffer = Buffer.from(body.content, 'utf8');
  } else if (typeof body.text === 'string') {
    rawBuffer = Buffer.from(body.text, 'utf8');
  }

  if (!rawBuffer || rawBuffer.length === 0) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'preset file content (dataBase64 or content) is required');
  }
  if (rawBuffer.length > MAX_IMPORT_BYTES) {
    throw new GbridgeError(413, 'gbridge/payload_too_large', `preset file exceeds ${Math.round(MAX_IMPORT_BYTES / (1024 * 1024))}MB limit`);
  }

  const isZipMagic = rawBuffer.length >= 4 && rawBuffer[0] === 0x50 && rawBuffer[1] === 0x4b && (rawBuffer[2] === 0x03 || rawBuffer[2] === 0x05);
  const isGzipMagic = rawBuffer.length >= 2 && rawBuffer[0] === 0x1f && rawBuffer[1] === 0x8b;
  const isArchive =
    isZipMagic ||
    isGzipMagic ||
    ext === '.zip' ||
    ext === '.tgz' ||
    lowerFilename.endsWith('.tar.gz') ||
    ext === '.tar';

  let detectedFormat = 'unknown';
  let patchYaml = '';
  let presetId = overrideId;
  let presetName = overrideName;
  let presetDesc = overrideDesc;
  let extraFiles = [];
  let suggestedDefault = false;

  if (isArchive) {
    const tmpDir = await mkdtemp(join(tmpdir(), 'gbridge-preset-import-'));
    const archiveExt = isZipMagic ? '.zip' : (lowerFilename.endsWith('.tar.gz') ? '.tar.gz' : (ext || '.zip'));
    const archivePath = join(tmpDir, `upload${archiveExt}`);
    try {
      await writeFile(archivePath, rawBuffer);
      const { listArchiveFile, readArchiveEntry } = await loadArchiveInspector();
      const listing = await listArchiveFile(archivePath, { maxEntries: 500 });
      const fileEntries = (listing.entries || []).filter(
        (e) => !e.isDir && !e.path.startsWith('__MACOSX/') && !basename(e.path).startsWith('._'),
      );
      if (fileEntries.length === 0) {
        throw new GbridgeError(400, 'gbridge/preset_empty_archive', '压缩包内未找到任何预设文件');
      }

      const commonPrefix = stripCommonArchivePrefix(fileEntries.map((e) => e.path));
      const filesByRel = new Map();
      let extractedCount = 0;
      let totalUnpackedBytes = 0;
      for (const entry of fileEntries) {
        if (extractedCount >= MAX_ARCHIVE_EXTRACT_FILES) break;
        if (entry.size > MAX_ARCHIVE_FILE_BYTES) continue;
        const rel = commonPrefix && entry.path.startsWith(commonPrefix)
          ? entry.path.slice(commonPrefix.length)
          : entry.path;
        if (!isSafePresetExtraRelPath(rel)) continue;
        const remainingBytes = MAX_ARCHIVE_TOTAL_UNPACKED_BYTES - totalUnpackedBytes;
        const declaredSize = Number.isFinite(entry.size) && entry.size > 0 ? entry.size : 0;
        if (declaredSize > remainingBytes) {
          throw new GbridgeError(
            413,
            'gbridge/payload_too_large',
            `preset archive exceeds ${Math.round(MAX_ARCHIVE_TOTAL_UNPACKED_BYTES / (1024 * 1024))}MB unpacked limit`,
          );
        }
        let extracted;
        try {
          extracted = await readArchiveEntry(archivePath, entry.path, {
            maxBytes: Math.min(MAX_ARCHIVE_FILE_BYTES, remainingBytes),
          });
        } catch (err) {
          if (err?.status === 413) {
            throw new GbridgeError(
              413,
              'gbridge/payload_too_large',
              `preset archive exceeds ${Math.round(MAX_ARCHIVE_TOTAL_UNPACKED_BYTES / (1024 * 1024))}MB unpacked limit`,
            );
          }
          throw err;
        }
        const unpackedLen = extracted?.bytes?.length ?? 0;
        totalUnpackedBytes += unpackedLen;
        if (totalUnpackedBytes > MAX_ARCHIVE_TOTAL_UNPACKED_BYTES) {
          throw new GbridgeError(
            413,
            'gbridge/payload_too_large',
            `preset archive exceeds ${Math.round(MAX_ARCHIVE_TOTAL_UNPACKED_BYTES / (1024 * 1024))}MB unpacked limit`,
          );
        }
        filesByRel.set(rel, extracted.bytes);
        extractedCount++;
      }

      // Check optional default-preset hint
      for (const [rel, buf] of filesByRel.entries()) {
        if (/default-preset.*\.ya?ml$/i.test(basename(rel))) {
          const defId = parseDefaultOptionalYaml(buf.toString('utf8'));
          if (defId) suggestedDefault = true;
        }
      }

      // 1) Official DSH 0.2.x Bundle (`package.json` with `dsh.bundle.patch`)
      const pkgBuf = filesByRel.get('package.json');
      if (pkgBuf) {
        let pkgObj = null;
        try {
          pkgObj = JSON.parse(pkgBuf.toString('utf8'));
        } catch (err) {
          logSuppressed(ctx?.logger, 'preset-manager', err, { level: 'debug', detail: 'invalid package.json inside preset archive' });
        }
        const patchRef = pkgObj?.dsh?.bundle?.patch;
        if (typeof patchRef === 'string' && patchRef.trim()) {
          const normPatch = posix.normalize(patchRef.replace(/^\.\//, ''));
          const patchBuf = filesByRel.get(normPatch);
          if (patchBuf) {
            detectedFormat = 'dsh-bundle-zip';
            const rawPatch = patchBuf.toString('utf8');
            const meta = parsePresetYamlMeta(rawPatch);
            presetId = presetId || sanitizePresetId(meta.id || pkgObj.grassbagPreset?.id || pkgObj.name || basename(filename, ext));
            presetName = presetName ?? meta.name ?? pkgObj.dsh?.meta?.title?.zh ?? pkgObj.dsh?.meta?.title?.en ?? presetId;
            presetDesc = presetDesc ?? meta.description ?? pkgObj.description ?? '';
            patchYaml = normalizeToCordisPatchYaml(rawPatch, {
              id: presetId,
              ...(overrideName !== undefined ? { name: overrideName } : {}),
              ...(overrideDesc !== undefined ? { description: overrideDesc } : {}),
            });
            for (const [rel, buf] of filesByRel.entries()) {
              if (rel !== 'package.json' && rel !== normPatch) {
                extraFiles.push({ path: rel, content: buf });
              }
            }
          }
        }
      }

      // 2) DSH Patch Export `.zip` (`preset-*.insert.yml`, `cordis.patch.yml`, `*.insert.yml`, `*.patch.yml`)
      if (!patchYaml) {
        const ymlCandidates = [...filesByRel.entries()]
          .filter(([rel]) => /\.ya?ml$/i.test(rel) && !/default-preset/i.test(basename(rel)))
          .sort(([a], [b]) => {
            const score = (p) => {
              const lower = p.toLowerCase();
              if (lower.includes('insert.yml') || lower.includes('cordis.patch')) return 0;
              if (lower.includes('preset')) return 1;
              return 2;
            };
            return score(a) - score(b);
          });

        for (const [rel, buf] of ymlCandidates) {
          const txt = buf.toString('utf8');
          const meta = parsePresetYamlMeta(txt);
          if (meta.hasAgentPresetRow || meta.plugins.length > 0 || meta.id) {
            detectedFormat = rel.toLowerCase().includes('preset.yml') ? 'dsh-legacy-zip' : 'dsh-patch-zip';
            // Also check for companion prompt-inject.md if YAML lacks inline prefix
            let companionPrompt = '';
            const promptBuf = filesByRel.get('prompt-inject.md') || filesByRel.get('prompt.md');
            if (promptBuf && !meta.personaPrefix.trim()) {
              companionPrompt = promptBuf.toString('utf8');
            }
            const baseYaml = meta.hasAgentPresetRow || meta.plugins.length > 0
              ? null
              : await readBasePresetYaml(gateway, peer, basePreset, ctx?.logger);
            presetId = presetId || sanitizePresetId(meta.id || basename(rel, extname(rel)) || basename(filename, ext));
            presetName = presetName ?? meta.name ?? presetId;
            presetDesc = presetDesc ?? meta.description ?? '';
            patchYaml = normalizeToCordisPatchYaml(txt, {
              id: presetId,
              ...(overrideName !== undefined ? { name: overrideName } : {}),
              ...(overrideDesc !== undefined ? { description: overrideDesc } : {}),
              ...(companionPrompt ? { personaPrefix: companionPrompt } : {}),
              basePresetYaml: baseYaml,
            });
            for (const [erel, ebuf] of filesByRel.entries()) {
              if (erel !== rel && erel !== 'package.json') {
                extraFiles.push({ path: erel, content: ebuf });
              }
            }
            break;
          }
        }
      }

      // 3) Prompt-only `.zip` (`prompt-inject.md`, `*.md`, `*.json`)
      if (!patchYaml) {
        const mdEntry =
          [...filesByRel.entries()].find(([rel]) => /^prompt/i.test(basename(rel)) && /\.(md|txt)$/i.test(rel)) ||
          [...filesByRel.entries()].find(([rel]) => /\.(md|txt)$/i.test(rel) && !/^readme/i.test(basename(rel))) ||
          [...filesByRel.entries()].find(([rel]) => /\.json$/i.test(rel) && basename(rel).toLowerCase() !== 'package.json');

        if (!mdEntry) {
          throw new GbridgeError(
            400,
            'gbridge/preset_unrecognized_archive',
            '未能在压缩包中识别有效的预设定义（支持 cordis.patch.yml / preset-*.insert.yml / preset.yml / prompt-inject.md）',
          );
        }
        const [rel, buf] = mdEntry;
        const txt = buf.toString('utf8');
        const baseYaml = await readBasePresetYaml(gateway, peer, basePreset, ctx?.logger);
        if (/\.json$/i.test(rel)) {
          detectedFormat = 'json-in-zip';
          const parsedJson = parseJsonPresetObject(txt, basename(filename, ext));
          presetId = presetId || parsedJson.id;
          presetName = presetName ?? parsedJson.name;
          presetDesc = presetDesc ?? parsedJson.description;
          patchYaml = parsedJson.cordisPatchYaml
            ? normalizeToCordisPatchYaml(parsedJson.cordisPatchYaml, { id: presetId, name: presetName, description: presetDesc })
            : buildCordisPresetPatchYaml({
                id: presetId,
                name: presetName,
                description: presetDesc,
                order: parsedJson.order,
                personaPrefix: parsedJson.personaPrefix,
                personaSuffix: parsedJson.personaSuffix,
                basePresetYaml: baseYaml,
              });
        } else {
          detectedFormat = 'prompt-zip';
          const stem = basename(filename, ext);
          presetId = presetId || sanitizePresetId(stem);
          presetName = presetName ?? deriveNameFromMarkdown(txt, stem);
          presetDesc = presetDesc ?? `从 ${filename} 导入的人设预设`;
          patchYaml = buildCordisPresetPatchYaml({
            id: presetId,
            name: presetName,
            description: presetDesc,
            personaPrefix: txt,
            basePresetYaml: baseYaml,
          });
          extraFiles.push({ path: 'prompt-inject.md', content: buf });
        }
      }
    } finally {
      await rm(tmpDir, { recursive: true, force: true }).catch(ignoreCleanupError);
    }
  } else {
    const text = rawBuffer.toString('utf8');
    const stem = basename(filename, ext) || 'custom-preset';
    if (ext === '.json' || text.trimStart().startsWith('{')) {
      detectedFormat = 'single-json';
      const parsedJson = parseJsonPresetObject(text, stem);
      presetId = presetId || parsedJson.id;
      presetName = presetName ?? parsedJson.name;
      presetDesc = presetDesc ?? parsedJson.description;
      const baseYaml = parsedJson.cordisPatchYaml ? null : await readBasePresetYaml(gateway, peer, basePreset, ctx?.logger);
      patchYaml = parsedJson.cordisPatchYaml
        ? normalizeToCordisPatchYaml(parsedJson.cordisPatchYaml, { id: presetId, name: presetName, description: presetDesc })
        : buildCordisPresetPatchYaml({
            id: presetId,
            name: presetName,
            description: presetDesc,
            order: parsedJson.order,
            personaPrefix: parsedJson.personaPrefix,
            personaSuffix: parsedJson.personaSuffix,
            basePresetYaml: baseYaml,
          });
    } else if (ext === '.yml' || ext === '.yaml') {
      detectedFormat = 'single-yaml';
      const meta = parsePresetYamlMeta(text);
      const baseYaml = meta.hasAgentPresetRow || meta.plugins.length > 0
        ? null
        : await readBasePresetYaml(gateway, peer, basePreset, ctx?.logger);
      presetId = presetId || sanitizePresetId(meta.id || stem);
      presetName = presetName ?? meta.name ?? presetId;
      presetDesc = presetDesc ?? meta.description ?? '';
      patchYaml = normalizeToCordisPatchYaml(text, {
        id: presetId,
        ...(overrideName !== undefined ? { name: overrideName } : {}),
        ...(overrideDesc !== undefined ? { description: overrideDesc } : {}),
        basePresetYaml: baseYaml,
      });
    } else {
      // Plain `.md` / `.txt` system prompt
      detectedFormat = 'single-markdown';
      const baseYaml = await readBasePresetYaml(gateway, peer, basePreset, ctx?.logger);
      presetId = presetId || sanitizePresetId(stem);
      presetName = presetName ?? deriveNameFromMarkdown(text, stem);
      presetDesc = presetDesc ?? `从 ${filename} 导入的提示词预设`;
      patchYaml = buildCordisPresetPatchYaml({
        id: presetId,
        name: presetName,
        description: presetDesc,
        personaPrefix: text,
        basePresetYaml: baseYaml,
      });
      extraFiles.push({ path: 'prompt-inject.md', content: Buffer.from(text, 'utf8') });
    }
  }

  presetId = sanitizePresetId(presetId || 'custom-preset');
  if (PROTECTED_PRESET_IDS.has(presetId)) {
    presetId = `${presetId}-custom`;
    patchYaml = applyMetadataOverridesToPatchYaml(patchYaml, { id: presetId });
  }

  if (!overwrite) {
    const existingLocal = await scanLocalPresetBundles(getPresetsRoot(ctx), ctx?.logger);
    if (existingLocal.some((p) => p.id === presetId)) {
      throw new GbridgeError(409, 'gbridge/preset_conflict', `预设 "${presetId}" 已存在，请勾选覆盖或修改预设 ID`);
    }
  }

  const finalMeta = parsePresetYamlMeta(patchYaml);
  const res = await materializeAndInstallPreset({
    ctx,
    gateway,
    hub,
    peer,
    presetId,
    bundleName: bundleNameForPresetId(presetId),
    name: presetName || finalMeta.name || presetId,
    description: presetDesc ?? finalMeta.description ?? '',
    patchYaml,
    extraFiles,
    importMeta: {
      format: detectedFormat,
      originalFilename: filename,
      importedAt: new Date().toISOString(),
      userModified: true,
    },
    setAsDefault: explicitSetDefault !== null ? explicitSetDefault : false,
  });

  await markBundledPresetUserModified({ ctx, presetId, patchYaml, logger: ctx?.logger }).catch((err) => {
    logSuppressed(ctx?.logger, 'preset-manager', err, { level: 'debug', detail: 'markBundledPresetUserModified after import failed' });
  });

  return {
    ...res,
    format: detectedFormat,
    suggestedDefault,
  };
}

function parseJsonPresetObject(jsonText, fallbackStem) {
  let obj;
  try {
    obj = JSON.parse(jsonText);
  } catch {
    throw new GbridgeError(400, 'gbridge/invalid_json', '预设 JSON 文件格式不正确');
  }
  if (!obj || typeof obj !== 'object' || Array.isArray(obj)) {
    throw new GbridgeError(400, 'gbridge/validation_error', '预设 JSON 顶层必须是对象');
  }
  const id = sanitizePresetId(obj.id || obj.presetId || fallbackStem);
  const name = String(obj.name || obj.title || id).trim();
  const description = String(obj.description || '').trim();
  const order = Number.isFinite(Number(obj.order)) ? Number(obj.order) : 50;
  const personaPrefix = String(obj.personaPrefix ?? obj.prefix ?? obj.systemPrompt ?? obj.prompt ?? '');
  const personaSuffix = String(obj.personaSuffix ?? obj.suffix ?? '');
  const cordisPatchYaml = typeof obj.cordisPatchYaml === 'string' && obj.cordisPatchYaml.trim()
    ? obj.cordisPatchYaml
    : (typeof obj.yaml === 'string' && obj.yaml.trim() ? obj.yaml : null);
  return { id, name, description, order, personaPrefix, personaSuffix, cordisPatchYaml };
}

// ---------------- CRUD & Export APIs ----------------

export async function listPresetsEnriched({ ctx, gateway, peer }) {
  const logger = ctx?.logger;
  const coalesced = (key, fn) =>
    typeof gateway?.callCoalesced === 'function' ? gateway.callCoalesced(key, fn) : fn();
  const [liveRes, localBundles, bundlesRes, settingsRes] = await Promise.allSettled([
    gateway?.has?.('agentPresets/list')
      ? coalesced('agentPresets/list', () => gateway.call('agentPresets/list', {}, { peer }))
      : { presets: [] },
    scanLocalPresetBundles(getPresetsRoot(ctx), logger),
    gateway?.has?.('pluginManager/listBundles')
      ? coalesced('pluginManager/listBundles', () => gateway.call('pluginManager/listBundles', {}, { peer }))
      : [],
    gateway?.has?.('settings/describe')
      ? coalesced('settings/describe', () => gateway.call('settings/describe', {}, { peer }))
      : (gateway?.has?.('settings/read')
          ? gateway.call('settings/read', { ns: 'agent-preset-registry' }, { peer })
          : null),
  ]);

  const rawLive = liveRes.status === 'fulfilled' ? liveRes.value : null;
  const liveList = Array.isArray(rawLive) ? rawLive : (Array.isArray(rawLive?.presets) ? rawLive.presets : []);
  const localList = localBundles.status === 'fulfilled' ? localBundles.value : [];
  const allBundles = bundlesRes.status === 'fulfilled' && Array.isArray(bundlesRes.value) ? bundlesRes.value : [];
  const rawSettings = settingsRes.status === 'fulfilled' ? settingsRes.value : null;
  const regVal = Array.isArray(rawSettings?.namespaces)
    ? rawSettings.namespaces.find((n) => String(n?.ns || '') === 'agent-preset-registry')?.value
    : (rawSettings?.value ?? rawSettings);
  const selectedDefault = typeof regVal?.selectedDefault === 'string' && regVal.selectedDefault.trim()
    ? regVal.selectedDefault.trim()
    : null;

  const localById = new Map(localList.map((p) => [p.id, p]));
  const bundleByName = new Map(allBundles.map((b) => [String(b?.name || ''), b]));

  // Only active bundles can describe the provenance of a live preset.
  // DSH 0.3 also lists inactive profile templates: its Web and SDK profiles
  // declare the same row IDs, even when the SDK profile was never enabled.
  const presetBundleMap = new Map();
  for (const b of allBundles) {
    if (b?.enabled === false) continue;
    const rows = Array.isArray(b?.rows) ? b.rows : [];
    for (const r of rows) {
      if (String(r?.moduleName || '') === '@deepseek-ai/dsh-agent-preset') {
        const rid = String(r?.rowId || '');
        const inferredId = rid.startsWith('preset-') ? rid.slice('preset-'.length) : rid;
        if (inferredId) presetBundleMap.set(inferredId, b);
      }
    }
  }

  const merged = new Map();

  for (const p of liveList) {
    const id = String(p?.id || '').trim();
    if (!id) continue;
    const local = localById.get(id);
    const localBundle = local ? bundleByName.get(local.bundleName) : null;
    const ownerBundle = localBundle ?? presetBundleMap.get(id) ?? null;
    const isProtected = PROTECTED_PRESET_IDS.has(id);
    const isLocal = Boolean(local);
    // DSH core profile bundles (e.g. `@deepseek-ai/dsh-base`) set `official: false, removable: false`.
    // Classify them as `builtin`, reserving `plugin` for genuine third-party removable plugin bundles.
    const isBuiltinOwner =
      !ownerBundle ||
      ownerBundle.official === true ||
      ownerBundle.removable === false ||
      String(ownerBundle.name || '').startsWith('@deepseek-ai/');
    const source = isLocal
      ? 'local'
      : (isBuiltinOwner ? 'builtin' : 'plugin');
    const isDefault = selectedDefault
      ? id === selectedDefault
      : Boolean(p?.isDefault);

    merged.set(id, {
      id,
      name: String(p?.name || local?.name || id),
      description: String(p?.description ?? local?.description ?? ''),
      isDefault,
      broken: p?.broken ?? null,
      source,
      bundleName: local?.bundleName || ownerBundle?.name || null,
      managedByGrassbag: isLocal,
      editable: isLocal,
      removable: isLocal || (Boolean(ownerBundle?.removable) && !isProtected),
      // agentPresets/list is the live registry. A same-ID bundle declaration
      // is not an availability signal; keep explicit GrassBag-local disables.
      enabled: p?.enabled !== false && localBundle?.enabled !== false,
      pendingRestart: false,
      order: local?.order ?? null,
      pluginCount: local ? local.plugins.length : null,
      hasPersona: local ? Boolean(local.personaPrefix.trim()) : null,
      bundled: Boolean(local?.grassbagPreset?.bundled === true),
      bundledRev: local?.grassbagPreset?.bundledRev ?? null,
    });
  }

  // Include GrassBag local presets not yet loaded into live DSH (e.g. pending restart or disabled)
  for (const local of localList) {
    if (merged.has(local.id)) continue;
    const ownerBundle = bundleByName.get(local.bundleName) || null;
    const enabled = ownerBundle ? ownerBundle.enabled !== false : true;
    merged.set(local.id, {
      id: local.id,
      name: local.name || local.id,
      description: local.description || '',
      isDefault: selectedDefault ? local.id === selectedDefault : false,
      broken: null,
      source: 'local',
      bundleName: local.bundleName,
      managedByGrassbag: true,
      editable: true,
      removable: true,
      enabled,
      pendingRestart: enabled,
      order: local.order,
      pluginCount: local.plugins.length,
      hasPersona: Boolean(local.personaPrefix.trim()),
      bundled: Boolean(local.grassbagPreset?.bundled === true),
      bundledRev: local.grassbagPreset?.bundledRev ?? null,
    });
  }

  const presets = [...merged.values()];
  const canHoldDefault = (p) => p && p.enabled !== false && !p.broken;
  const resolvedDefault = (selectedDefault && presets.some((p) => p.id === selectedDefault && canHoldDefault(p)))
    ? selectedDefault
    : (presets.find((p) => p.isDefault && canHoldDefault(p))?.id ||
        presets.find((p) => p.id === 'standard' && canHoldDefault(p))?.id ||
        presets.find((p) => canHoldDefault(p))?.id ||
        'standard');
  for (const p of presets) {
    p.isDefault = p.id === resolvedDefault;
  }
  return {
    presets,
    selectedDefault: resolvedDefault,
  };
}

export async function readPresetEnriched({ ctx, gateway, peer, presetId }) {
  const cleanId = String(presetId || '').trim();
  if (!cleanId) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'preset id is required');
  }

  const [listData, localBundles] = await Promise.all([
    listPresetsEnriched({ ctx, gateway, peer }),
    scanLocalPresetBundles(getPresetsRoot(ctx), ctx?.logger),
  ]);
  const summary = listData.presets.find((p) => p.id === cleanId) || null;
  const local = localBundles.find((p) => p.id === cleanId) || null;

  let liveRead = null;
  if (gateway?.has?.('agentPresets/read')) {
    try {
      liveRead = await gateway.call('agentPresets/read', { agentPreset: cleanId }, { peer });
    } catch (err) {
      if (!local) throw err;
      logSuppressed(ctx?.logger, 'preset-manager', err, { level: 'debug', detail: `agentPresets/read(${cleanId}) falling back to local disk` });
    }
  }

  const content = typeof liveRead?.content === 'string' && liveRead.content.trim()
    ? liveRead.content
    : (local?.rawPatchYaml || '');
  const parsed = parsePresetYamlMeta(local?.rawPatchYaml || content);

  return {
    id: cleanId,
    agentPreset: cleanId,
    name: summary?.name || liveRead?.name || parsed.name || cleanId,
    description: summary?.description || liveRead?.description || parsed.description || '',
    isDefault: Boolean(summary?.isDefault),
    broken: summary?.broken ?? null,
    source: summary?.source || (local ? 'local' : 'builtin'),
    bundleName: summary?.bundleName || local?.bundleName || null,
    managedByGrassbag: Boolean(local),
    editable: Boolean(local),
    removable: summary ? summary.removable : Boolean(local),
    enabled: summary ? summary.enabled : true,
    pendingRestart: Boolean(summary?.pendingRestart),
    order: parsed.order,
    personaPrefix: parsed.personaPrefix,
    personaSuffix: parsed.personaSuffix,
    plugins: parsed.plugins,
    content,
    rawPatchYaml: local?.rawPatchYaml || null,
    bundled: Boolean(local?.grassbagPreset?.bundled === true),
    bundledRev: local?.grassbagPreset?.bundledRev ?? null,
  };
}

export async function createLocalPreset({ ctx, gateway, hub, peer, body }) {
  const rawName = String(body.name || '').trim();
  const rawId = String(body.id || body.presetId || rawName || '').trim();
  if (!rawId && !rawName) {
    throw new GbridgeError(400, 'gbridge/validation_error', '预设名称或 ID 不能为空');
  }
  const presetId = sanitizePresetId(rawId || rawName);
  if (PROTECTED_PRESET_IDS.has(presetId)) {
    throw new GbridgeError(400, 'gbridge/preset_protected', `内置预设 ID "${presetId}" 不可覆盖，请换一个 ID`);
  }

  const overwrite = Boolean(body.overwrite);
  if (!overwrite) {
    const existingLocal = await scanLocalPresetBundles(getPresetsRoot(ctx), ctx?.logger);
    if (existingLocal.some((p) => p.id === presetId)) {
      throw new GbridgeError(409, 'gbridge/preset_conflict', `本地预设 "${presetId}" 已存在`);
    }
  }

  const displayName = rawName || presetId;
  const description = String(body.description || '').trim();
  const order = Number.isFinite(Number(body.order)) ? Math.round(Number(body.order)) : 50;
  const basePreset = typeof body.basePreset === 'string' && body.basePreset.trim() ? body.basePreset.trim() : 'standard';

  let patchYaml;
  if (typeof body.rawYaml === 'string' && body.rawYaml.trim()) {
    const baseYaml = await readBasePresetYaml(gateway, peer, basePreset, ctx?.logger);
    patchYaml = normalizeToCordisPatchYaml(body.rawYaml, {
      id: presetId,
      name: displayName,
      description,
      order,
      basePresetYaml: baseYaml,
    });
  } else {
    const baseYaml = await readBasePresetYaml(gateway, peer, basePreset, ctx?.logger);
    patchYaml = buildCordisPresetPatchYaml({
      id: presetId,
      name: displayName,
      description,
      order,
      personaPrefix: String(body.personaPrefix ?? body.prompt ?? ''),
      personaSuffix: String(body.personaSuffix ?? ''),
      basePresetYaml: baseYaml,
    });
  }

  const created = await materializeAndInstallPreset({
    ctx,
    gateway,
    hub,
    peer,
    presetId,
    bundleName: bundleNameForPresetId(presetId),
    name: displayName,
    description,
    patchYaml,
    importMeta: {
      format: 'grassbag-created',
      basePreset,
      createdAt: new Date().toISOString(),
      userModified: true,
    },
    setAsDefault: Boolean(body.setAsDefault),
  });

  if (overwrite) {
    await markBundledPresetUserModified({ ctx, presetId, patchYaml, logger: ctx?.logger }).catch((err) => {
      logSuppressed(ctx?.logger, 'preset-manager', err, { level: 'debug', detail: 'markBundledPresetUserModified after create overwrite failed' });
    });
  }

  return created;
}

export async function updateLocalPreset({ ctx, gateway, hub, peer, presetId, body }) {
  const cleanId = sanitizePresetId(presetId);
  if (PROTECTED_PRESET_IDS.has(cleanId)) {
    throw new GbridgeError(403, 'gbridge/preset_protected', `内置预设 "${cleanId}" 为只读，请先克隆为本地预设后再编辑`);
  }
  const localBundles = await scanLocalPresetBundles(getPresetsRoot(ctx), ctx?.logger);
  const existing = localBundles.find((p) => p.id === cleanId);
  if (!existing) {
    throw new GbridgeError(404, 'gbridge/preset_not_found', `未找到可编辑的本地预设 "${cleanId}"`);
  }

  let nextPatchYaml;
  if (typeof body.rawYaml === 'string' && body.rawYaml.trim()) {
    nextPatchYaml = normalizeToCordisPatchYaml(body.rawYaml, {
      id: cleanId,
      ...(body.name !== undefined ? { name: body.name } : {}),
      ...(body.description !== undefined ? { description: body.description } : {}),
    });
  } else {
    nextPatchYaml = applyMetadataOverridesToPatchYaml(existing.rawPatchYaml, {
      ...(body.name !== undefined ? { name: body.name } : {}),
      ...(body.description !== undefined ? { description: body.description } : {}),
      ...(body.order !== undefined ? { order: body.order } : {}),
      ...(body.personaPrefix !== undefined ? { personaPrefix: body.personaPrefix } : {}),
      ...(body.personaSuffix !== undefined ? { personaSuffix: body.personaSuffix } : {}),
    });
  }

  // Preserve existing companion files (README.md, docs, etc.) and keep `prompt-inject.md` in sync.
  const preservedExtras = [];
  try {
    const existingDirReal = await realpath(existing.dir);
    const existingEntries = await readdir(existingDirReal, { withFileTypes: true });
    for (const ent of existingEntries) {
      if (!ent.isFile() || ent.isSymbolicLink()) continue;
      if (ent.name === 'package.json' || ent.name === 'cordis.patch.yml' || ent.name === 'prompt-inject.md') continue;
      try {
        const content = await readFileContainedNoFollow(existingDirReal, join(existingDirReal, ent.name), {
          maxBytes: MAX_LOCAL_PRESET_FILE_BYTES,
          encoding: null,
        });
        preservedExtras.push({ path: ent.name, content });
      } catch (readErr) {
        logSuppressed(ctx?.logger, 'preset-manager', readErr, { level: 'debug', detail: `skipping unsafe companion file ${ent.name}` });
      }
    }
  } catch (err) {
    ignoreCleanupError(err);
  }

  const parsed = parsePresetYamlMeta(nextPatchYaml);
  if (parsed.personaPrefix && parsed.personaPrefix.trim()) {
    preservedExtras.push({ path: 'prompt-inject.md', content: Buffer.from(parsed.personaPrefix, 'utf8') });
  }

  const nextImportMeta = {
    ...(existing.grassbagPreset || {}),
    userModified: true,
    updatedAt: new Date().toISOString(),
  };
  // Clear stock bundled contentHash so a future revision bump never overwrites the user's edits.
  delete nextImportMeta.contentHash;

  const result = await materializeAndInstallPreset({
    ctx,
    gateway,
    hub,
    peer,
    presetId: cleanId,
    bundleName: existing.bundleName || bundleNameForPresetId(cleanId),
    name: parsed.name || existing.name || cleanId,
    description: parsed.description ?? existing.description ?? '',
    patchYaml: nextPatchYaml,
    extraFiles: preservedExtras,
    importMeta: nextImportMeta,
    setAsDefault: Boolean(body.setAsDefault),
  });

  await markBundledPresetUserModified({ ctx, presetId: cleanId, patchYaml: nextPatchYaml, logger: ctx?.logger }).catch((err) => {
    logSuppressed(ctx?.logger, 'preset-manager', err, { level: 'debug', detail: 'markBundledPresetUserModified after update failed' });
  });

  return result;
}

export async function deleteLocalPreset({ ctx, gateway, hub, peer, presetId }) {
  const cleanId = String(presetId || '').trim();
  if (!cleanId) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'preset id is required');
  }
  if (PROTECTED_PRESET_IDS.has(cleanId)) {
    throw new GbridgeError(403, 'gbridge/preset_protected', `内置预设 "${cleanId}" 不可删除`);
  }

  const logger = ctx?.logger;
  const listData = await listPresetsEnriched({ ctx, gateway, peer });
  const target = listData.presets.find((p) => p.id === cleanId);
  const localBundles = await scanLocalPresetBundles(getPresetsRoot(ctx), logger);
  const local = localBundles.find((p) => p.id === cleanId);

  if (!target && !local) {
    throw new GbridgeError(404, 'gbridge/preset_not_found', `未找到预设 "${cleanId}"`);
  }
  if (target && !target.removable && !local) {
    throw new GbridgeError(403, 'gbridge/preset_protected', `预设 "${cleanId}" 不支持删除`);
  }

  // Dispose live in-process handle first so removal takes effect immediately
  const hadLiveHandle = await unregisterLocalPresetLive(cleanId);

  const bundleName = local?.bundleName || target?.bundleName || null;
  let removeResult = null;
  if (bundleName && gateway?.has?.('pluginManager/removeBundle')) {
    // Also uninstall any matching DSH bundle (including legacy installs from older GrassBag versions)
    // whenever it actually exists in `pluginManager/listBundles`, even if `hadLiveHandle` was true.
    let shouldRemoveBundle = !hadLiveHandle;
    if (hadLiveHandle && gateway.has('pluginManager/listBundles')) {
      const bundles = await gateway.call('pluginManager/listBundles', {}, { peer }).catch(() => []);
      shouldRemoveBundle = Array.isArray(bundles) && bundles.some((b) => String(b?.name || '') === bundleName);
    }
    if (shouldRemoveBundle) {
      try {
        removeResult = await gateway.call('pluginManager/removeBundle', { name: bundleName }, { peer });
      } catch (err) {
        logSuppressed(logger, 'preset-manager', err, { level: 'warn', detail: `removeBundle(${bundleName}) failed during preset delete` });
      }
    }
  }

  if (local?.dir) {
    const rootReal = await realpath(resolve(getPresetsRoot(ctx))).catch(() => null);
    const localStat = await lstat(local.dir).catch(() => null);
    if (rootReal && localStat && !localStat.isSymbolicLink() && localStat.isDirectory() && isStrictlyInsideRoot(rootReal, local.dir)) {
      await rm(local.dir, { recursive: true, force: true }).catch(ignoreCleanupError);
      invalidateLocalPresetBundlesCache(getPresetsRoot(ctx));
    }
  }

  // If this preset ships with GrassBag, remember the user removed it so boot seeding does not
  // bring it back until the bundled revision changes.
  await markBundledPresetRemoved({ ctx, presetId: cleanId, logger }).catch((err) => {
    logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: 'mark bundled preset removed failed' });
  });

  // Reset default back to `standard` if we just deleted the active default preset
  if (listData.selectedDefault === cleanId && (gateway?.has?.('settings/update') || gateway?.has?.('settings/mutate'))) {
    await writeSettingsPatch(gateway, 'agent-preset-registry', { selectedDefault: 'standard' }, { peer }).catch((err) => {
      logSuppressed(logger, 'preset-manager', err, { level: 'debug', detail: 'reset selectedDefault to standard failed' });
    });
  }

  if (hub && typeof hub.publish === 'function') {
    hub.publish('host', 'presets.changed', { action: 'delete', presetId: cleanId, bundleName });
  }

  return {
    deleted: true,
    presetId: cleanId,
    bundleName,
    restartRequired: String(removeResult?.application || '') === 'restart-required',
  };
}

function buildSinglePresetExportEntries(detail) {
  const safeId = sanitizePresetId(detail.id);
  const patchYaml = detail.rawPatchYaml
    ? normalizePresetPatchYamlForCompatibility(detail.rawPatchYaml)
    : normalizeToCordisPatchYaml(detail.content || '', {
        id: safeId,
        name: detail.name,
        description: detail.description,
      });
  const pkg = buildBundlePackageJson({
    presetId: safeId,
    bundleName: bundleNameForPresetId(safeId),
    name: detail.name,
    description: detail.description,
    importMeta: { exportedAt: new Date().toISOString() },
  });

  const defaultOptYaml = [
    `# 可选：将新会话默认预设设为 ${safeId}`,
    '- id: agent-preset-registry',
    '  config:',
    '    default: standard',
    `    selectedDefault: ${yamlInlineString(safeId)}`,
    '',
  ].join('\n');

  const readme = [
    `# ${detail.name} (${safeId})`,
    '',
    detail.description || '由 GrassBag 导出的 DSH 智能体预设包。',
    '',
    '## 包含文件',
    '',
    `- \`preset-${safeId}.insert.yml\`: DSH Cordis 预设补丁文件（可直接导入 GrassBag 或合并到桌面端 \`cordis.patch.yml\`）`,
    '- `package.json` / `cordis.patch.yml`: 标准 DSH 0.2.x 预设扩展包结构',
    ...(detail.personaPrefix?.trim() ? ['- `prompt-inject.md`: 独立提取的人设系统提示词原文'] : []),
    '- `default-preset-optional.yml`: 可选默认预设切换片段',
    '',
  ].join('\n');

  const entries = [
    { path: `preset-${safeId}.insert.yml`, content: patchYaml },
    { path: 'cordis.patch.yml', content: patchYaml },
    { path: 'package.json', content: `${JSON.stringify(pkg, null, 2)}\n` },
    { path: 'default-preset-optional.yml', content: defaultOptYaml },
    { path: 'README.md', content: readme },
  ];
  if (detail.personaPrefix && detail.personaPrefix.trim()) {
    entries.push({ path: 'prompt-inject.md', content: detail.personaPrefix });
  }
  return { safeId, patchYaml, entries };
}

export async function exportPresetYaml({ ctx, gateway, peer, presetId }) {
  const detail = await readPresetEnriched({ ctx, gateway, peer, presetId });
  const { safeId, patchYaml } = buildSinglePresetExportEntries(detail);
  return {
    id: safeId,
    name: detail.name,
    description: detail.description,
    filename: `preset-${safeId}.insert.yml`,
    yaml: patchYaml,
    personaPrefix: detail.personaPrefix || '',
  };
}

export async function exportPresetZip({ ctx, gateway, peer, presetId }) {
  const detail = await readPresetEnriched({ ctx, gateway, peer, presetId });
  const { safeId, entries } = buildSinglePresetExportEntries(detail);
  const buffer = buildZipBuffer(entries);
  return {
    filename: `preset-${safeId}-export.zip`,
    buffer,
    size: buffer.length,
    presetId: safeId,
  };
}

export async function exportAllPresetsZip({ ctx, gateway, peer }) {
  const listData = await listPresetsEnriched({ ctx, gateway, peer });
  const items = Array.isArray(listData.presets) ? listData.presets : [];
  if (items.length === 0) {
    throw new GbridgeError(404, 'gbridge/preset_not_found', '当前宿主机没有可导出的预设');
  }
  const allEntries = [];
  const exportedIds = [];
  for (const item of items) {
    try {
      const detail = await readPresetEnriched({ ctx, gateway, peer, presetId: item.id });
      const { safeId, entries } = buildSinglePresetExportEntries(detail);
      exportedIds.push(`${detail.name} (${safeId})`);
      for (const e of entries) {
        allEntries.push({ path: `${safeId}/${e.path}`, content: e.content });
      }
    } catch (err) {
      logSuppressed(ctx?.logger, 'preset-manager', err, { level: 'warn', detail: `exportAll skipped preset ${item.id}` });
    }
  }
  if (allEntries.length === 0) {
    throw new GbridgeError(404, 'gbridge/preset_not_found', '未能导出任何有效预设');
  }
  const summaryReadme = [
    '# DSH 预设批量导出包（GrassBag）',
    '',
    `共导出 ${exportedIds.length} 个预设：`,
    '',
    ...exportedIds.map((label) => `- ${label}`),
    '',
    '每个子目录均包含 `preset-<id>.insert.yml`、`cordis.patch.yml`、`package.json` 及人设原文 `prompt-inject.md`（如有），可直接压缩单目录或直接导入其中的 `.insert.yml` 文件到 GrassBag。',
    '',
  ].join('\n');
  allEntries.unshift({ path: 'README.md', content: summaryReadme });

  const buffer = buildZipBuffer(allEntries);
  return {
    filename: 'dsh-presets-all-export.zip',
    buffer,
    size: buffer.length,
    count: exportedIds.length,
  };
}
