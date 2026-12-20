/**
 * GrassBag iOS Dual-Layer Container Compatibility Shim (`ios-shim.mjs`)
 * Loaded via `--import` in the NodeMobile 24 DSH Worker (`--jitless --expose-internals`).
 *
 * 1. Dual-stack mobile DNS (`ipv4first`), Happy Eyeballs (500ms), fallback resolvers,
 *    and 15s TCP keep-alive probes for long-lived DeepSeek SSE streams on cellular/Wi-Fi.
 * 2. Safe `os.cpus()`, `os.networkInterfaces()`, `os.homedir()`, `os.tmpdir()`, and
 *    cross-directory `EXDEV` `fs.rename` fallback inside the iOS app sandbox.
 * 3. `module.registerHooks` pure-JS/ImageIO redirects for native addons (`flock`, `sharp`,
 *    `node-addon-require-builtin`, `@vscode/ripgrep`) so `@deepseek-ai/dsh` runs unpatched.
 * 4. Native ARM64 NodeMobile `rg` interceptor (`0% iSH`, `0% wget` loopback) for
 *    `child_process.spawn` / `execFile` when invoking `rg` or `/usr/local/bin/rg`.
 * 5. `node:child_process` (`spawn`, `exec`, `execFile`) delegation to the embedded
 *    `iSH-ARM64` Alpine Linux container (`spawnIshCommand`) with:
 *    - `options.timeout` + `options.killSignal` (`SIGTERM` -> `SIGKILL` grace escalation)
 *    - `options.signal` (`AbortSignal`) cancellation
 *    - Bounded iSH concurrency semaphore (default `maxConcurrent = 2`, thermal-throttlable to `1`)
 */
import './ios-intl-segmenter-shim.mjs';
import childProcess from 'node:child_process';
import dns from 'node:dns';
import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import * as nodeModule from 'node:module';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { PassThrough } from 'node:stream';
import { pathToFileURL } from 'node:url';
import { guestPathToHost } from './ios-path-map.mjs';

let lazySpawnIshCommandPromise = null;
async function loadSpawnIshCommand() {
  if (!lazySpawnIshCommandPromise) {
    lazySpawnIshCommandPromise = import('./ios-ish-rpc.mjs').then((m) => m.spawnIshCommand);
  }
  return lazySpawnIshCommandPromise;
}

const { registerHooks, syncBuiltinESMExports } = nodeModule;

// 1. Mobile network & DNS hardening
try {
  dns.setDefaultResultOrder?.('ipv4first');
} catch {}
try {
  net.setDefaultAutoSelectFamily?.(true);
  net.setDefaultAutoSelectFamilyAttemptTimeout?.(500);
} catch {}
try {
  const servers = dns.getServers();
  if (!servers || servers.length === 0 || (servers.length === 1 && servers[0] === '127.0.0.1')) {
    dns.setServers(['223.5.5.5', '119.29.29.29', '8.8.8.8', '1.1.1.1']);
  }
} catch {
  try {
    dns.setServers(['223.5.5.5', '8.8.8.8', '1.1.1.1']);
  } catch {}
}

if (typeof net.Socket?.prototype?.connect === 'function') {
  const origConnect = net.Socket.prototype.connect;
  net.Socket.prototype.connect = function grassbagIosKeepAliveConnect(...args) {
    const first = args[0];
    const isUnix =
      typeof first === 'string' ||
      (first && typeof first === 'object' && typeof first.path === 'string' && first.path.length > 0);
    if (!isUnix) {
      const host =
        typeof first === 'object' && first !== null
          ? first.host
          : typeof args[1] === 'string'
            ? args[1]
            : undefined;
      const isLoopback =
        host === '127.0.0.1' || host === '::1' || host === 'localhost' || host === '::ffff:127.0.0.1';
      if (!isLoopback) {
        this.once('connect', () => {
          try {
            this.setKeepAlive(true, 15_000);
            this.setNoDelay(true);
          } catch {}
        });
      }
    }
    return origConnect.apply(this, args);
  };
}

// 2. OS & filesystem sandbox stabilization
const origCpus = os.cpus;
os.cpus = function safeIosCpus() {
  try {
    const list = origCpus.call(os);
    if (Array.isArray(list) && list.length > 0) return list;
  } catch {}
  return Array.from({ length: 6 }, () => ({
    model: 'Apple ARM64 (GrassBag iOS)',
    speed: 2400,
    times: { user: 100, nice: 0, sys: 50, idle: 1000, irq: 0 },
  }));
};

const origNetIf = os.networkInterfaces;
os.networkInterfaces = function safeIosNetworkInterfaces() {
  try {
    const res = origNetIf.call(os);
    if (res && Object.keys(res).length > 0) return res;
  } catch {}
  return {
    lo0: [
      {
        address: '127.0.0.1',
        netmask: '255.0.0.0',
        family: 'IPv4',
        mac: '00:00:00:00:00:00',
        internal: true,
        cidr: '127.0.0.1/8',
      },
    ],
  };
};

if (process.env.HOME) {
  os.homedir = () => process.env.HOME;
}
if (process.env.TMPDIR) {
  os.tmpdir = () => process.env.TMPDIR;
}

const origRenameSync = fs.renameSync;
fs.renameSync = function exdevSafeRenameSync(oldPath, newPath) {
  try {
    return origRenameSync.call(fs, oldPath, newPath);
  } catch (err) {
    if (err && err.code === 'EXDEV') {
      fs.cpSync(oldPath, newPath, { recursive: true, force: true });
      fs.rmSync(oldPath, { recursive: true, force: true });
      return;
    }
    throw err;
  }
};

const origRenameAsync = fs.promises.rename;
fs.promises.rename = async function exdevSafeRename(oldPath, newPath) {
  try {
    return await origRenameAsync.call(fs.promises, oldPath, newPath);
  } catch (err) {
    if (err && err.code === 'EXDEV') {
      await fs.promises.cp(oldPath, newPath, { recursive: true, force: true });
      await fs.promises.rm(oldPath, { recursive: true, force: true });
      return;
    }
    throw err;
  }
};

// 3. Module resolution redirects for native addons on iOS
const FLOCK_URL = new URL('./ios-flock-shim.mjs', import.meta.url).href;
const SHARP_URL = new URL('./ios-sharp-shim.mjs', import.meta.url).href;
const RG_URL = new URL('./ios-ripgrep-shim.mjs', import.meta.url).href;
const REQ_BUILTIN_URL = new URL('./ios-require-builtin-shim.mjs', import.meta.url).href;

const ADDON_REDIRECTS = new Map([
  ['@deepseek-ai/node-addon-system', FLOCK_URL],
  ['@deepseek-ai/node-addon-system/flock', FLOCK_URL],
  ['sharp', SHARP_URL],
  ['@vscode/ripgrep', RG_URL],
  ['node-addon-require-builtin', REQ_BUILTIN_URL],
  ['node-addon-require-builtin-darwin-arm64', REQ_BUILTIN_URL],
  ['node-addon-require-builtin-linux-arm64-gnu', REQ_BUILTIN_URL],
]);

const resolvedEngineDir = process.env.GRASSBAG_IOS_ENGINE_DIR
  ? path.resolve(process.env.GRASSBAG_IOS_ENGINE_DIR)
  : '';
const engineDirUrlPrefix = resolvedEngineDir
  ? pathToFileURL(resolvedEngineDir + path.sep).href
  : '';
const engineRootPkgPath = resolvedEngineDir
  ? path.join(resolvedEngineDir, 'package.json')
  : '';
const engineParentUrl =
  engineRootPkgPath && fs.existsSync(engineRootPkgPath)
    ? pathToFileURL(engineRootPkgPath).href
    : '';

function isBarePackageSpecifier(specifier) {
  return (
    typeof specifier === 'string' &&
    specifier.length > 0 &&
    !specifier.startsWith('.') &&
    !specifier.startsWith('/') &&
    !specifier.startsWith('#') &&
    !specifier.startsWith('node:') &&
    !specifier.startsWith('file:') &&
    !specifier.startsWith('data:') &&
    !nodeModule.isBuiltin(specifier)
  );
}

if (typeof registerHooks === 'function') {
  registerHooks({
    resolve(specifier, context, nextResolve) {
      const redirected = ADDON_REDIRECTS.get(specifier);
      if (redirected) {
        return { url: redirected, format: 'module', shortCircuit: true };
      }
      if (
        engineParentUrl &&
        isBarePackageSpecifier(specifier) &&
        context.parentURL &&
        !context.parentURL.startsWith(engineDirUrlPrefix)
      ) {
        try {
          return nextResolve(specifier, { ...context, parentURL: engineParentUrl });
        } catch {
          // Fall through to standard resolution relative to parentURL
        }
      }
      return nextResolve(specifier, context);
    },
  });
}

// ============================================================================
// 4. Native ARM64 NodeMobile Ripgrep (`rg`) Fast Path (0% iSH, 0% wget loopback)
// ============================================================================
const DEFAULT_IGNORED_DIRS = new Set(['.git', 'node_modules']);
export const DEFAULT_RG_MAX_FILE_BYTES = 4 * 1024 * 1024; // 4 MiB
export const RG_FILE_CONCURRENCY = 4;

const RG_TYPE_EXTENSIONS = new Map([
  ['js', ['.js', '.mjs', '.cjs', '.jsx']],
  ['ts', ['.ts', '.mts', '.cts', '.tsx']],
  ['py', ['.py', '.pyi']],
  ['dart', ['.dart']],
  ['swift', ['.swift']],
  ['json', ['.json', '.jsonc']],
  ['md', ['.md', '.markdown']],
  ['markdown', ['.md', '.markdown']],
  ['sh', ['.sh', '.bash', '.zsh']],
  ['c', ['.c', '.h']],
  ['cpp', ['.cc', '.cpp', '.cxx', '.hpp', '.hh', '.hxx', '.h']],
  ['objc', ['.m', '.mm', '.h']],
  ['yaml', ['.yml', '.yaml']],
  ['html', ['.html', '.htm']],
  ['css', ['.css', '.scss', '.less']],
  ['rust', ['.rs']],
  ['go', ['.go']],
  ['java', ['.java']],
  ['kt', ['.kt', '.kts']],
  ['kotlin', ['.kt', '.kts']],
]);

export function isNativeRgCommand(command) {
  if (typeof command !== 'string') return false;
  const trimmed = command.trim();
  return (
    trimmed === 'rg' ||
    trimmed === '/usr/local/bin/rg' ||
    trimmed === '/usr/bin/rg' ||
    trimmed === '/opt/homebrew/bin/rg'
  );
}

function escapeRegExpLiteral(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function parseByteSizeSpec(raw) {
  const m = String(raw || '').trim().match(/^(\d+(?:\.\d+)?)\s*([kKmMgG])?$/);
  if (!m) return DEFAULT_RG_MAX_FILE_BYTES;
  const n = Number(m[1]);
  if (!Number.isFinite(n) || n <= 0) return DEFAULT_RG_MAX_FILE_BYTES;
  const unit = (m[2] || '').toUpperCase();
  if (unit === 'K') return Math.floor(n * 1024);
  if (unit === 'M') return Math.floor(n * 1024 * 1024);
  if (unit === 'G') return Math.floor(n * 1024 * 1024 * 1024);
  return Math.floor(n);
}

function globBodyToRegExpSource(pattern) {
  let out = '';
  let i = 0;
  while (i < pattern.length) {
    const ch = pattern[i];
    if (ch === '*') {
      if (pattern[i + 1] === '*') {
        if (pattern[i + 2] === '/') {
          out += '(?:.*/)?';
          i += 3;
          continue;
        }
        out += '.*';
        i += 2;
        continue;
      }
      out += '[^/]*';
      i += 1;
      continue;
    }
    if (ch === '?') {
      out += '[^/]';
      i += 1;
      continue;
    }
    if (ch === '{') {
      const closeIdx = pattern.indexOf('}', i + 1);
      if (closeIdx > i + 1) {
        const parts = pattern
          .slice(i + 1, closeIdx)
          .split(',')
          .map((p) => globBodyToRegExpSource(p));
        out += `(?:${parts.join('|')})`;
        i = closeIdx + 1;
        continue;
      }
    }
    if (ch === '[') {
      const closeIdx = pattern.indexOf(']', i + 1);
      if (closeIdx > i + 1) {
        let cls = pattern.slice(i + 1, closeIdx);
        if (cls.startsWith('!')) cls = `^${cls.slice(1)}`;
        out += `[${cls}]`;
        i = closeIdx + 1;
        continue;
      }
    }
    out += escapeRegExpLiteral(ch);
    i += 1;
  }
  return out;
}

function compileRipgrepGlob(rawPattern, caseInsensitive = false) {
  let pat = String(rawPattern || '');
  let negated = false;
  if (pat.startsWith('!')) {
    negated = true;
    pat = pat.slice(1);
  }
  const dirOnly = pat.endsWith('/');
  if (dirOnly) {
    pat = pat.slice(0, -1);
  }
  const anchored = pat.startsWith('/');
  if (anchored) {
    pat = pat.slice(1);
  }
  const matchBasename = !anchored && !pat.includes('/');
  const flags = caseInsensitive ? 'i' : '';
  const body = globBodyToRegExpSource(pat);
  const re = new RegExp(`^${body}$`, flags);
  const prefixRe = dirOnly ? new RegExp(`^${body}(?:/.*)?$`, flags) : null;
  return {
    negated,
    dirOnly,
    matchBasename,
    test(relPosix, isDir = false) {
      const target = matchBasename ? path.posix.basename(relPosix) : relPosix;
      if (dirOnly) {
        if (isDir && re.test(target)) return true;
        return prefixRe ? prefixRe.test(relPosix) : false;
      }
      return re.test(target);
    },
  };
}

export function parseRipgrepArgs(rawArgs) {
  const opts = {
    version: false,
    filesOnly: false,
    filesWithMatches: false,
    countOnly: false,
    quiet: false,
    invertMatch: false,
    lineNumber: null,
    withFilename: null,
    column: false,
    vimgrep: false,
    jsonOutput: false,
    nullSeparator: false,
    caseMode: 'sensitive', // 'sensitive' | 'insensitive' | 'smart'
    fixedStrings: false,
    wordRegexp: false,
    hidden: false,
    followSymlinks: false,
    maxCount: 0,
    maxDepth: Infinity,
    maxFileSizeBytes: DEFAULT_RG_MAX_FILE_BYTES,
    globs: [],
    includeTypes: [],
    excludeTypes: [],
    patterns: [],
    paths: [],
  };

  const skipValueFlags = new Set([
    '--color',
    '--colors',
    '--sort',
    '--sortr',
    '--threads',
    '-j',
    '--encoding',
    '-E',
    '--engine',
    '--context-separator',
    '--field-context-separator',
    '--field-match-separator',
    '--path-separator',
    '-A',
    '--after-context',
    '-B',
    '--before-context',
    '-C',
    '--context',
    '--max-columns',
    '--replace',
    '-r',
    '--ignore-file',
  ]);

  const shortSkipValueFlags = new Set(['j', 'E', 'A', 'B', 'C', 'r', 'M']);

  let positionalOnly = false;
  const positionals = [];

  const applyShortFlag = (ch) => {
    switch (ch) {
      case 'V':
        opts.version = true;
        break;
      case 'v':
        opts.invertMatch = true;
        break;
      case 'n':
        opts.lineNumber = true;
        break;
      case 'N':
        opts.lineNumber = false;
        break;
      case 'H':
        opts.withFilename = true;
        break;
      case 'h':
        opts.withFilename = false;
        break;
      case 'i':
        opts.caseMode = 'insensitive';
        break;
      case 's':
        opts.caseMode = 'sensitive';
        break;
      case 'S':
        opts.caseMode = 'smart';
        break;
      case 'F':
        opts.fixedStrings = true;
        break;
      case 'w':
        opts.wordRegexp = true;
        break;
      case 'l':
        opts.filesWithMatches = true;
        break;
      case 'c':
        opts.countOnly = true;
        break;
      case 'q':
        opts.quiet = true;
        break;
      case 'L':
        opts.followSymlinks = true;
        break;
      case '.':
        opts.hidden = true;
        break;
      case '0':
        opts.nullSeparator = true;
        break;
      default:
        break;
    }
  };

  for (let i = 0; i < rawArgs.length; i += 1) {
    const arg = String(rawArgs[i]);
    if (positionalOnly) {
      positionals.push(arg);
      continue;
    }
    if (arg === '--') {
      positionalOnly = true;
      continue;
    }
    if (arg === '--version' || arg === '-V') {
      opts.version = true;
      continue;
    }
    if (arg === '--files') {
      opts.filesOnly = true;
      continue;
    }
    if (arg === '--files-with-matches') {
      opts.filesWithMatches = true;
      continue;
    }
    if (arg === '--count') {
      opts.countOnly = true;
      continue;
    }
    if (arg === '--quiet') {
      opts.quiet = true;
      continue;
    }
    if (arg === '--invert-match') {
      opts.invertMatch = true;
      continue;
    }
    if (arg === '--line-number') {
      opts.lineNumber = true;
      continue;
    }
    if (arg === '--no-line-number') {
      opts.lineNumber = false;
      continue;
    }
    if (arg === '--with-filename') {
      opts.withFilename = true;
      continue;
    }
    if (arg === '--no-filename') {
      opts.withFilename = false;
      continue;
    }
    if (arg === '--column') {
      opts.column = true;
      continue;
    }
    if (arg === '--vimgrep') {
      opts.vimgrep = true;
      opts.lineNumber = true;
      opts.column = true;
      opts.withFilename = true;
      continue;
    }
    if (arg === '--json') {
      opts.jsonOutput = true;
      continue;
    }
    if (arg === '--null') {
      opts.nullSeparator = true;
      continue;
    }
    if (arg === '--ignore-case') {
      opts.caseMode = 'insensitive';
      continue;
    }
    if (arg === '--case-sensitive') {
      opts.caseMode = 'sensitive';
      continue;
    }
    if (arg === '--smart-case') {
      opts.caseMode = 'smart';
      continue;
    }
    if (arg === '--fixed-strings') {
      opts.fixedStrings = true;
      continue;
    }
    if (arg === '--word-regexp') {
      opts.wordRegexp = true;
      continue;
    }
    if (arg === '--hidden') {
      opts.hidden = true;
      continue;
    }
    if (arg === '--follow') {
      opts.followSymlinks = true;
      continue;
    }
    if (arg === '--no-follow') {
      opts.followSymlinks = false;
      continue;
    }
    if (arg === '-uu' || arg === '-uuu') {
      opts.hidden = true;
      continue;
    }
    if (arg === '-g' || arg === '--glob') {
      if (i + 1 < rawArgs.length) {
        opts.globs.push(compileRipgrepGlob(rawArgs[++i], false));
      }
      continue;
    }
    if (arg.startsWith('--glob=')) {
      opts.globs.push(compileRipgrepGlob(arg.slice('--glob='.length), false));
      continue;
    }
    if (arg.startsWith('-g') && arg.length > 2) {
      opts.globs.push(compileRipgrepGlob(arg.slice(2), false));
      continue;
    }
    if (arg === '--iglob') {
      if (i + 1 < rawArgs.length) {
        opts.globs.push(compileRipgrepGlob(rawArgs[++i], true));
      }
      continue;
    }
    if (arg.startsWith('--iglob=')) {
      opts.globs.push(compileRipgrepGlob(arg.slice('--iglob='.length), true));
      continue;
    }
    if (arg === '-e' || arg === '--regexp') {
      if (i + 1 < rawArgs.length) {
        opts.patterns.push(String(rawArgs[++i]));
      }
      continue;
    }
    if (arg.startsWith('--regexp=')) {
      opts.patterns.push(arg.slice('--regexp='.length));
      continue;
    }
    if (arg === '-m' || arg === '--max-count') {
      if (i + 1 < rawArgs.length) {
        const parsed = Number.parseInt(String(rawArgs[++i]), 10);
        if (Number.isFinite(parsed) && parsed > 0) opts.maxCount = parsed;
      }
      continue;
    }
    if (arg.startsWith('--max-count=')) {
      const parsed = Number.parseInt(arg.slice('--max-count='.length), 10);
      if (Number.isFinite(parsed) && parsed > 0) opts.maxCount = parsed;
      continue;
    }
    if (arg === '--max-depth') {
      if (i + 1 < rawArgs.length) {
        const parsed = Number.parseInt(String(rawArgs[++i]), 10);
        if (Number.isFinite(parsed) && parsed >= 0) opts.maxDepth = parsed;
      }
      continue;
    }
    if (arg.startsWith('--max-depth=')) {
      const parsed = Number.parseInt(arg.slice('--max-depth='.length), 10);
      if (Number.isFinite(parsed) && parsed >= 0) opts.maxDepth = parsed;
      continue;
    }
    if (arg === '--max-filesize') {
      if (i + 1 < rawArgs.length) {
        opts.maxFileSizeBytes = parseByteSizeSpec(rawArgs[++i]);
      }
      continue;
    }
    if (arg.startsWith('--max-filesize=')) {
      opts.maxFileSizeBytes = parseByteSizeSpec(arg.slice('--max-filesize='.length));
      continue;
    }
    if (arg === '-t' || arg === '--type') {
      if (i + 1 < rawArgs.length) {
        opts.includeTypes.push(String(rawArgs[++i]).toLowerCase());
      }
      continue;
    }
    if (arg.startsWith('--type=')) {
      opts.includeTypes.push(arg.slice('--type='.length).toLowerCase());
      continue;
    }
    if (arg === '-T' || arg === '--type-not') {
      if (i + 1 < rawArgs.length) {
        opts.excludeTypes.push(String(rawArgs[++i]).toLowerCase());
      }
      continue;
    }
    if (arg.startsWith('--type-not=')) {
      opts.excludeTypes.push(arg.slice('--type-not='.length).toLowerCase());
      continue;
    }
    if (skipValueFlags.has(arg)) {
      if (i + 1 < rawArgs.length) i += 1;
      continue;
    }
    if (arg.startsWith('--')) {
      // Unknown or compatibility flag (--no-config, --color=never, --no-heading, etc.)
      continue;
    }
    if (arg.startsWith('-') && arg.length > 1) {
      for (let j = 1; j < arg.length; j += 1) {
        const ch = arg[j];
        const rest = arg.slice(j + 1);
        const takeValue = () => {
          if (rest.length > 0) return rest;
          if (i + 1 < rawArgs.length) return String(rawArgs[++i]);
          return null;
        };
        if (ch === 'g') {
          const val = takeValue();
          if (val !== null) opts.globs.push(compileRipgrepGlob(val, false));
          break;
        }
        if (ch === 'e') {
          const val = takeValue();
          if (val !== null) opts.patterns.push(val);
          break;
        }
        if (ch === 'm') {
          const val = takeValue();
          if (val !== null) {
            const parsed = Number.parseInt(val, 10);
            if (Number.isFinite(parsed) && parsed > 0) opts.maxCount = parsed;
          }
          break;
        }
        if (ch === 't') {
          const val = takeValue();
          if (val !== null) opts.includeTypes.push(val.toLowerCase());
          break;
        }
        if (ch === 'T') {
          const val = takeValue();
          if (val !== null) opts.excludeTypes.push(val.toLowerCase());
          break;
        }
        if (shortSkipValueFlags.has(ch)) {
          takeValue();
          break;
        }
        applyShortFlag(ch);
      }
      continue;
    }
    positionals.push(arg);
  }

  if (!opts.filesOnly && opts.patterns.length === 0 && positionals.length > 0) {
    opts.patterns.push(positionals.shift());
  }
  opts.paths = positionals.length > 0 ? positionals : ['.'];
  return opts;
}

function matchesGlobFilters(globs, relPosix, isDir = false) {
  if (!globs || globs.length === 0) return true;
  if (isDir) {
    // Only prune directories on explicit negative globs; positive globs may match nested files.
    for (const g of globs) {
      if (g.negated && g.test(relPosix, true)) {
        return false;
      }
    }
    return true;
  }
  const hasPositive = globs.some((g) => !g.negated);
  let allowed = !hasPositive;
  for (const g of globs) {
    if (g.test(relPosix, false)) {
      allowed = !g.negated;
    }
  }
  return allowed;
}

function matchesTypeFilters(includeTypes, excludeTypes, filename) {
  const ext = path.extname(filename).toLowerCase();
  if (excludeTypes.length > 0) {
    for (const t of excludeTypes) {
      const exts = RG_TYPE_EXTENSIONS.get(t);
      if (exts && exts.includes(ext)) return false;
    }
  }
  if (includeTypes.length > 0) {
    for (const t of includeTypes) {
      const exts = RG_TYPE_EXTENSIONS.get(t);
      if (exts && exts.includes(ext)) return true;
    }
    return false;
  }
  return true;
}

function resolveSearchTarget(rawTarget, baseCwd) {
  const str = String(rawTarget || '.');
  if (str === '.' || str === './') {
    return { absPath: baseCwd, displayBase: '', isDefaultDot: true };
  }
  if (path.isAbsolute(str)) {
    let absPath = str;
    if (!fs.existsSync(absPath)) {
      const mapped = guestPathToHost(str);
      if (mapped !== str && fs.existsSync(mapped)) {
        absPath = mapped;
      }
    }
    return { absPath, displayBase: str, isDefaultDot: false };
  }
  return {
    absPath: path.resolve(baseCwd, str),
    displayBase: str.replace(/\/+$/, ''),
    isDefaultDot: false,
  };
}

function formatRgDisplayPath(displayBase, relPosix) {
  if (!displayBase) return relPosix;
  if (!relPosix) return displayBase;
  return `${displayBase.replace(/\/+$/, '')}/${relPosix}`;
}

function buildSearchRegex(opts) {
  const parts = opts.patterns.map((p) => {
    const body = opts.fixedStrings ? escapeRegExpLiteral(p) : p;
    return opts.wordRegexp ? `\\b(?:${body})\\b` : `(?:${body})`;
  });
  const combined = parts.join('|');
  let caseInsensitive = opts.caseMode === 'insensitive';
  if (opts.caseMode === 'smart') {
    caseInsensitive = !opts.patterns.some((p) => /[A-Z]/.test(p));
  }
  const flags = caseInsensitive ? 'i' : '';
  return {
    testRe: new RegExp(combined, flags),
    globalRe: new RegExp(combined, `${flags}g`),
  };
}

function isLikelyBinaryBuffer(buf) {
  const probeLen = Math.min(buf.length, 8192);
  for (let i = 0; i < probeLen; i += 1) {
    if (buf[i] === 0) return true;
  }
  return false;
}

export function createNativeRgChildProcess(args, options = {}) {
  const child = new EventEmitter();
  const stdin = new PassThrough();
  const stdout = new PassThrough();
  const stderr = new PassThrough();
  child.stdin = stdin;
  child.stdout = stdout;
  child.stderr = stderr;
  child.pid = Math.floor(1000 + Math.random() * 28000);
  child.exitCode = null;
  child.signalCode = null;
  child.killed = false;
  child._timedOut = false;
  child._aborted = false;
  child._killSignal = null;

  const killSignal = typeof options.killSignal === 'string' && options.killSignal ? options.killSignal : 'SIGTERM';
  const timeoutMs =
    Number.isFinite(Number(options.timeout)) && Number(options.timeout) > 0
      ? Math.floor(Number(options.timeout))
      : 0;

  let settled = false;
  let cancelled = false;
  let timeoutTimer = null;

  const finish = (code, sig = null) => {
    if (settled) return;
    settled = true;
    cancelled = true;
    if (timeoutTimer) {
      clearTimeout(timeoutTimer);
      timeoutTimer = null;
    }
    options.signal?.removeEventListener?.('abort', onAbort);
    child.exitCode = code;
    child.signalCode = sig;
    stdout.end();
    stderr.end();
    child.emit('exit', code, sig);
    child.emit('close', code, sig);
  };

  const cancelWith = (sig, { isTimeout = false, isAbort = false } = {}) => {
    if (settled) return;
    cancelled = true;
    child.killed = true;
    if (isTimeout) child._timedOut = true;
    if (isAbort) child._aborted = true;
    const effectiveSig = typeof sig === 'string' && sig.length > 0 ? sig : killSignal;
    if (!child._killSignal) child._killSignal = effectiveSig;
    finish(null, child._killSignal);
  };

  const onAbort = () => cancelWith(killSignal, { isAbort: true });

  child.kill = (sig = killSignal) => {
    cancelWith(sig);
    return true;
  };
  child.unref = () => child;
  child.ref = () => child;

  if (options.signal?.aborted) {
    process.nextTick(() => cancelWith(killSignal, { isAbort: true }));
    return child;
  }
  options.signal?.addEventListener?.('abort', onAbort, { once: true });

  if (timeoutMs > 0) {
    timeoutTimer = setTimeout(() => cancelWith(killSignal, { isTimeout: true }), timeoutMs);
    timeoutTimer.unref?.();
  }

  const baseCwd = options.cwd ? path.resolve(String(options.cwd)) : process.cwd();

  setImmediate(async () => {
    if (cancelled) return;
    try {
      const parsed = parseRipgrepArgs(args);
      if (parsed.version) {
        stdout.write('ripgrep 14.1.0 (grassbag-ios-native)\n');
        finish(0, null);
        return;
      }

      if (!parsed.filesOnly && parsed.patterns.length === 0) {
        stderr.write('rg: missing search pattern\n');
        finish(2, null);
        return;
      }

      let regexPair = null;
      if (!parsed.filesOnly) {
        try {
          regexPair = buildSearchRegex(parsed);
        } catch (err) {
          stderr.write(`rg: regex parse error: ${err?.message || err}\n`);
          finish(2, null);
          return;
        }
      }

      const targets = parsed.paths.map((p) => resolveSearchTarget(p, baseCwd));
      const fileTasks = [];
      let anyDirTarget = false;
      let missingCount = 0;

      const walkDir = async (dirAbs, displayBase, relPrefix, depth) => {
        if (cancelled) return;
        if (depth > parsed.maxDepth) return;
        let entries;
        try {
          entries = await fs.promises.readdir(dirAbs, { withFileTypes: true });
        } catch {
          return;
        }
        entries.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));

        for (const entry of entries) {
          if (cancelled) return;
          const name = entry.name;
          if (DEFAULT_IGNORED_DIRS.has(name)) continue;
          if (!parsed.hidden && name.startsWith('.')) continue;

          const relPosix = relPrefix ? `${relPrefix}/${name}` : name;
          const fullAbs = path.join(dirAbs, name);

          let isDir = entry.isDirectory();
          let isFile = entry.isFile();
          if (entry.isSymbolicLink()) {
            if (!parsed.followSymlinks) continue;
            try {
              const st = await fs.promises.stat(fullAbs);
              isDir = st.isDirectory();
              isFile = st.isFile();
            } catch {
              continue;
            }
          }

          if (isDir) {
            if (!matchesGlobFilters(parsed.globs, relPosix, true)) continue;
            await walkDir(fullAbs, displayBase, relPosix, depth + 1);
          } else if (isFile) {
            if (!matchesGlobFilters(parsed.globs, relPosix, false)) continue;
            if (!matchesTypeFilters(parsed.includeTypes, parsed.excludeTypes, name)) continue;
            fileTasks.push({
              absPath: fullAbs,
              displayPath: formatRgDisplayPath(displayBase, relPosix),
            });
          }
        }
      };

      for (const target of targets) {
        if (cancelled) return;
        let st;
        try {
          st = parsed.followSymlinks
            ? await fs.promises.stat(target.absPath)
            : await fs.promises.lstat(target.absPath);
          if (st.isSymbolicLink() && !parsed.followSymlinks) {
            // Explicit file symlink target still readable via stat
            st = await fs.promises.stat(target.absPath);
          }
        } catch {
          missingCount += 1;
          stderr.write(`rg: ${target.displayBase || target.absPath}: No such file or directory\n`);
          continue;
        }

        if (st.isDirectory()) {
          anyDirTarget = true;
          await walkDir(target.absPath, target.displayBase, '', 0);
        } else if (st.isFile()) {
          const displayPath = target.displayBase || path.basename(target.absPath);
          const relPosix = path.posix.basename(displayPath);
          if (
            matchesGlobFilters(parsed.globs, relPosix, false) &&
            matchesTypeFilters(parsed.includeTypes, parsed.excludeTypes, relPosix)
          ) {
            fileTasks.push({ absPath: target.absPath, displayPath });
          }
        }
      }

      if (cancelled) return;

      if (parsed.filesOnly) {
        const sep = parsed.nullSeparator ? '\0' : '\n';
        for (const item of fileTasks) {
          if (cancelled) return;
          if (!parsed.quiet) {
            stdout.write(`${item.displayPath}${sep}`);
          }
        }
        finish(fileTasks.length > 0 ? 0 : missingCount > 0 ? 2 : 1, null);
        return;
      }

      const showFilename =
        parsed.withFilename !== null ? parsed.withFilename : (anyDirTarget || targets.length > 1);
      const showLineNumber = parsed.lineNumber === true || parsed.column || parsed.vimgrep;
      const pathSep = parsed.nullSeparator ? '\0' : ':';

      let totalMatches = 0;
      let cursor = 0;

      const processFile = async (item) => {
        if (cancelled) return;
        let st;
        try {
          st = await fs.promises.stat(item.absPath);
        } catch {
          return;
        }
        if (st.size > parsed.maxFileSizeBytes) return;

        let buf;
        try {
          buf = await fs.promises.readFile(item.absPath);
        } catch {
          return;
        }
        if (cancelled || isLikelyBinaryBuffer(buf)) return;

        const text = buf.toString('utf8');
        const lines = text.split(/\r?\n/);
        if (lines.length > 0 && lines[lines.length - 1] === '' && text.endsWith('\n')) {
          lines.pop();
        }

        let fileMatches = 0;
        let byteOffset = 0;
        const outLines = [];

        for (let idx = 0; idx < lines.length; idx += 1) {
          if (cancelled) return;
          const line = lines[idx];
          const lineBytes = Buffer.byteLength(line, 'utf8') + 1;

          regexPair.testRe.lastIndex = 0;
          const rawMatched = regexPair.testRe.test(line);
          if (parsed.invertMatch ? !rawMatched : rawMatched) {
            fileMatches += 1;
            totalMatches += 1;

            if (parsed.quiet) {
              cancelled = true;
              return;
            }

            if (parsed.filesWithMatches) {
              outLines.push(`${item.displayPath}${parsed.nullSeparator ? '\0' : '\n'}`);
              break;
            }

            if (parsed.jsonOutput) {
              const submatches = [];
              const gRe = new RegExp(regexPair.globalRe.source, regexPair.globalRe.flags);
              let m;
              while ((m = gRe.exec(line)) !== null) {
                const startChar = m.index;
                const matchText = m[0];
                const startByte = Buffer.byteLength(line.slice(0, startChar), 'utf8');
                const endByte = startByte + Buffer.byteLength(matchText, 'utf8');
                submatches.push({
                  match: { text: matchText },
                  start: startByte,
                  end: endByte,
                });
                if (matchText.length === 0) {
                  gRe.lastIndex += 1;
                }
              }
              outLines.push(
                `${JSON.stringify({
                  type: 'match',
                  data: {
                    path: { text: item.displayPath },
                    lines: { text: `${line}\n` },
                    line_number: idx + 1,
                    absolute_offset: byteOffset,
                    submatches,
                  },
                })}\n`,
              );
            } else if (!parsed.countOnly) {
              let prefix = '';
              if (showFilename) {
                prefix += `${item.displayPath}${pathSep}`;
              }
              if (showLineNumber) {
                prefix += `${idx + 1}:`;
              }
              if (parsed.column || parsed.vimgrep) {
                regexPair.testRe.lastIndex = 0;
                const m = regexPair.testRe.exec(line);
                prefix += `${(m ? m.index : 0) + 1}:`;
              }
              outLines.push(`${prefix}${line}\n`);
            }

            if (parsed.maxCount > 0 && fileMatches >= parsed.maxCount) {
              break;
            }
          }
          byteOffset += lineBytes;
        }

        if (parsed.countOnly && fileMatches > 0 && !parsed.quiet) {
          const prefix = showFilename ? `${item.displayPath}${pathSep}` : '';
          outLines.push(`${prefix}${fileMatches}\n`);
        }

        if (!cancelled && outLines.length > 0) {
          stdout.write(outLines.join(''));
        }
      };

      const workerCount = Math.min(RG_FILE_CONCURRENCY, Math.max(1, fileTasks.length));
      const workers = Array.from({ length: workerCount }, async () => {
        while (!cancelled) {
          const nextIdx = cursor++;
          if (nextIdx >= fileTasks.length) break;
          await processFile(fileTasks[nextIdx]);
        }
      });
      await Promise.all(workers);

      if (settled) return;
      if (parsed.quiet && totalMatches > 0) {
        finish(0, null);
        return;
      }
      finish(totalMatches > 0 ? 0 : missingCount > 0 ? 2 : 1, null);
    } catch (err) {
      if (!settled) {
        stderr.write(`rg: ${err?.message || err}\n`);
        finish(2, null);
      }
    }
  });

  return child;
}

// ============================================================================
// 5. iSH Concurrency Semaphore (default maxConcurrent = 2; thermal-throttlable to 1)
// ============================================================================
const DEFAULT_ISH_MAX_CONCURRENT = 2;
let explicitIshMaxConcurrent = null;
let ishActiveCount = 0;
const ishWaitQueue = [];

function createAbortError(message = 'The operation was aborted') {
  const err = new Error(message);
  err.name = 'AbortError';
  err.code = 'ABORT_ERR';
  return err;
}

export function getIshMaxConcurrency(env = process.env) {
  if (explicitIshMaxConcurrent !== null) {
    return explicitIshMaxConcurrent;
  }
  const src = env || {};
  const thermalThrottle =
    src.GB_IOS_THERMAL_THROTTLE === '1' ||
    src.GB_IOS_THERMAL_STATE === 'serious' ||
    src.GB_IOS_THERMAL_STATE === 'critical';
  if (thermalThrottle) {
    return 1;
  }
  const raw = src.GB_IOS_ISH_MAX_CONCURRENT ?? src.GRASSBAG_IOS_ISH_MAX_CONCURRENT;
  if (raw !== undefined && raw !== '') {
    const parsed = Number.parseInt(String(raw), 10);
    if (Number.isFinite(parsed) && parsed >= 1) {
      return Math.min(8, parsed);
    }
  }
  return DEFAULT_ISH_MAX_CONCURRENT;
}

function makeSlotRelease() {
  let released = false;
  return () => {
    if (released) return;
    released = true;
    ishActiveCount = Math.max(0, ishActiveCount - 1);
    drainIshQueue();
  };
}

function drainIshQueue() {
  while (ishActiveCount < getIshMaxConcurrency() && ishWaitQueue.length > 0) {
    const waiter = ishWaitQueue.shift();
    if (!waiter || waiter.cancelled) continue;
    waiter.cleanup();
    ishActiveCount += 1;
    waiter.resolve(makeSlotRelease());
  }
}

export function setIshMaxConcurrency(limit) {
  if (limit === null || limit === undefined) {
    explicitIshMaxConcurrent = null;
  } else {
    const parsed = Number.parseInt(String(limit), 10);
    if (Number.isFinite(parsed) && parsed >= 1) {
      explicitIshMaxConcurrent = Math.min(8, parsed);
    }
  }
  drainIshQueue();
  return getIshMaxConcurrency();
}

export function getIshConcurrencyState() {
  return {
    active: ishActiveCount,
    queued: ishWaitQueue.length,
    maxConcurrent: getIshMaxConcurrency(),
  };
}

export function acquireIshSlot(signal) {
  if (signal?.aborted) {
    return Promise.reject(createAbortError());
  }
  if (ishActiveCount < getIshMaxConcurrency()) {
    ishActiveCount += 1;
    return Promise.resolve(makeSlotRelease());
  }
  return new Promise((resolve, reject) => {
    const waiter = {
      cancelled: false,
      resolve,
      reject,
      cleanup: () => {},
    };
    const onAbort = () => {
      if (waiter.cancelled) return;
      waiter.cancelled = true;
      const idx = ishWaitQueue.indexOf(waiter);
      if (idx >= 0) ishWaitQueue.splice(idx, 1);
      reject(createAbortError());
    };
    if (signal) {
      signal.addEventListener('abort', onAbort, { once: true });
      waiter.cleanup = () => signal.removeEventListener('abort', onAbort);
    }
    ishWaitQueue.push(waiter);
  });
}

// ============================================================================
// 6. `node:child_process` -> iSH-ARM64 Alpine Linux delegation
// ============================================================================
export const IOS_ISH_DISABLED_MESSAGE =
  '当前版本为轻量化模式（已默认关闭 iSH），如需终端命令请连接远程主机';

export function isIshDisabled(env = process.env) {
  return (
    env?.GRASSBAG_IOS_ISH_AVAILABLE === '0' ||
    env?.GRASSBAG_IOS_EXECUTOR_MODE === 'nodemobile-only'
  );
}

export function createIshChildProcess(argv, options = {}) {
  const child = new EventEmitter();
  const stdin = new PassThrough();
  const stdout = new PassThrough();
  const stderr = new PassThrough();
  child.stdin = stdin;
  child.stdout = stdout;
  child.stderr = stderr;
  child.pid = Math.floor(1000 + Math.random() * 28000);
  child.exitCode = null;
  child.signalCode = null;
  child.killed = false;
  child._timedOut = false;
  child._aborted = false;
  child._killSignal = null;

  const timeoutMs =
    Number.isFinite(Number(options.timeout)) && Number(options.timeout) > 0
      ? Math.floor(Number(options.timeout))
      : 0;
  const killSignal =
    typeof options.killSignal === 'string' && options.killSignal.length > 0
      ? options.killSignal
      : 'SIGTERM';
  const sigkillGraceMs =
    Number.isFinite(Number(options._sigkillGraceMs)) && Number(options._sigkillGraceMs) >= 10
      ? Math.floor(Number(options._sigkillGraceMs))
      : 300;

  const stdinChunks = [];
  let stdinEnded = false;
  let settled = false;
  let remote = null;
  let slotRelease = null;
  let stdinTimer = null;
  let timeoutTimer = null;
  let sigkillTimer = null;
  let forceSettleTimer = null;
  const queueAbort = new AbortController();
  const rpcAbort = new AbortController();

  const clearTimers = () => {
    if (stdinTimer) {
      clearTimeout(stdinTimer);
      stdinTimer = null;
    }
    if (timeoutTimer) {
      clearTimeout(timeoutTimer);
      timeoutTimer = null;
    }
    if (sigkillTimer) {
      clearTimeout(sigkillTimer);
      sigkillTimer = null;
    }
    if (forceSettleTimer) {
      clearTimeout(forceSettleTimer);
      forceSettleTimer = null;
    }
  };

  const releaseSlot = () => {
    if (slotRelease) {
      const rel = slotRelease;
      slotRelease = null;
      rel();
    }
  };

  const settle = (exitCode, signalCode, emitErr = null) => {
    if (settled) return;
    settled = true;
    clearTimers();
    options.signal?.removeEventListener?.('abort', onExternalAbort);
    releaseSlot();
    child.exitCode = exitCode;
    child.signalCode = signalCode;
    if (emitErr) {
      child.emit('error', emitErr);
    }
    stdout.end();
    stderr.end();
    child.emit('exit', child.exitCode, child.signalCode);
    child.emit('close', child.exitCode, child.signalCode);
  };

  const terminateGuest = (sig = killSignal, { isTimeout = false, isAbort = false } = {}) => {
    if (settled) return;
    child.killed = true;
    if (isTimeout) child._timedOut = true;
    if (isAbort) child._aborted = true;
    const effectiveSig = typeof sig === 'string' && sig.length > 0 ? sig : killSignal;
    if (!child._killSignal) {
      child._killSignal = effectiveSig;
    }
    if (stdinTimer) {
      clearTimeout(stdinTimer);
      stdinTimer = null;
    }
    stdinEnded = true;

    if (!remote) {
      // Killed / timed out / aborted before reaching iSH (during stdin debounce or semaphore queue)
      queueAbort.abort();
      process.nextTick(() => settle(null, child._killSignal));
      return;
    }

    remote.kill(effectiveSig);

    if ((isTimeout || isAbort || effectiveSig === 'SIGKILL') && !sigkillTimer) {
      sigkillTimer = setTimeout(() => {
        sigkillTimer = null;
        if (settled) return;
        if (effectiveSig !== 'SIGKILL') {
          remote.kill('SIGKILL');
        }
        forceSettleTimer = setTimeout(() => {
          forceSettleTimer = null;
          if (settled) return;
          rpcAbort.abort();
          settle(null, child._killSignal || effectiveSig);
        }, Math.min(200, sigkillGraceMs));
        forceSettleTimer.unref?.();
      }, sigkillGraceMs);
      sigkillTimer.unref?.();
    }
  };

  const onExternalAbort = () => {
    terminateGuest(killSignal, { isAbort: true });
  };

  child.kill = (sig = killSignal) => {
    terminateGuest(typeof sig === 'string' ? sig : killSignal);
    return true;
  };
  child.unref = () => child;
  child.ref = () => child;

  if (options.signal?.aborted) {
    child.killed = true;
    child._aborted = true;
    child._killSignal = killSignal;
    process.nextTick(() => settle(null, killSignal));
    return child;
  }

  const effectiveEnv = options.env ? { ...process.env, ...options.env } : process.env;
  if (isIshDisabled(effectiveEnv)) {
    process.nextTick(() => {
      if (settled || child.killed) return;
      stderr.write(`${IOS_ISH_DISABLED_MESSAGE}\n`);
      settle(127, null);
    });
    return child;
  }

  options.signal?.addEventListener?.('abort', onExternalAbort, { once: true });

  if (timeoutMs > 0) {
    timeoutTimer = setTimeout(() => {
      timeoutTimer = null;
      terminateGuest(killSignal, { isTimeout: true });
    }, timeoutMs);
    timeoutTimer.unref?.();
  }

  stdin.on('data', (c) => stdinChunks.push(Buffer.isBuffer(c) ? c : Buffer.from(c)));

  const launch = async (stdinBuf) => {
    if (settled || child.killed) return;
    try {
      slotRelease = await acquireIshSlot(queueAbort.signal);
    } catch {
      settle(null, child._killSignal || killSignal);
      return;
    }
    if (settled || child.killed) {
      releaseSlot();
      settle(null, child._killSignal || killSignal);
      return;
    }
    try {
      const spawnIshCommand = await loadSpawnIshCommand();
      if (settled || child.killed) {
        releaseSlot();
        settle(null, child._killSignal || killSignal);
        return;
      }
      remote = spawnIshCommand({
        argv,
        cwd: options.cwd ? String(options.cwd) : process.cwd(),
        env: { ...process.env, ...(options.env || {}) },
        stdinData: stdinBuf,
        signal: rpcAbort.signal,
        onStdout: (chunk) => {
          if (!settled) stdout.write(chunk);
        },
        onStderr: (chunk) => {
          if (!settled) stderr.write(chunk);
        },
      });
      const outcome = await remote.done;
      if (child.killed) {
        settle(null, child._killSignal || outcome?.signal || killSignal);
      } else {
        settle(outcome?.exitCode ?? 0, outcome?.signal ?? null);
      }
    } catch (err) {
      process.nextTick(() => settle(127, null, err));
    }
  };

  // Start immediately if stdin is closed within 15ms, otherwise send buffered initial stdin.
  stdinTimer = setTimeout(() => {
    stdinTimer = null;
    if (!stdinEnded) {
      stdinEnded = true;
      launch(Buffer.concat(stdinChunks));
    }
  }, 15);
  stdinTimer.unref?.();

  stdin.once('end', () => {
    if (!stdinEnded) {
      stdinEnded = true;
      if (stdinTimer) {
        clearTimeout(stdinTimer);
        stdinTimer = null;
      }
      launch(Buffer.concat(stdinChunks));
    }
  });

  return child;
}

childProcess.spawn = function iosIshSpawn(command, args, options) {
  let actualArgs = [];
  let actualOpts = {};
  if (Array.isArray(args)) {
    actualArgs = args.map(String);
    actualOpts = options || {};
  } else if (args && typeof args === 'object') {
    actualOpts = args;
  }
  if (!actualOpts.shell && isNativeRgCommand(command)) {
    return createNativeRgChildProcess(actualArgs, actualOpts);
  }
  const argv = actualOpts.shell
    ? ['/bin/sh', '-c', [command, ...actualArgs].join(' ')]
    : [String(command), ...actualArgs];
  return createIshChildProcess(argv, actualOpts);
};

childProcess.execFile = function iosIshExecFile(file, args, options, callback) {
  let actualArgs = [];
  let actualOpts = {};
  let cb = callback;
  if (typeof args === 'function') {
    cb = args;
  } else if (Array.isArray(args)) {
    actualArgs = args.map(String);
    if (typeof options === 'function') cb = options;
    else actualOpts = options || {};
  } else if (args && typeof args === 'object') {
    actualOpts = args;
    if (typeof options === 'function') cb = options;
  }

  const child = childProcess.spawn(file, actualArgs, actualOpts);
  child.stdin.end();
  if (typeof cb === 'function') {
    const outChunks = [];
    const errChunks = [];
    child.stdout.on('data', (c) => outChunks.push(c));
    child.stderr.on('data', (c) => errChunks.push(c));
    child.once('close', (code, sig) => {
      const encoding = actualOpts.encoding === 'buffer' ? null : actualOpts.encoding || 'utf8';
      const outBuf = Buffer.concat(outChunks);
      const errBuf = Buffer.concat(errChunks);
      const outVal = encoding ? outBuf.toString(encoding) : outBuf;
      const errVal = encoding ? errBuf.toString(encoding) : errBuf;
      const effectiveSig =
        sig || child.signalCode || (child.killed ? child._killSignal : null) || null;
      if (code === 0 && !child.killed && !effectiveSig) {
        cb(null, outVal, errVal);
      } else {
        const cmdStr = actualArgs.length > 0 ? `${file} ${actualArgs.join(' ')}` : String(file);
        const msg = child._aborted
          ? `Command aborted: ${cmdStr}`
          : child._timedOut
            ? `Command timed out: ${cmdStr}`
            : `Command failed: ${cmdStr} (${code ?? effectiveSig})`;
        const err = Object.assign(new Error(msg), {
          killed: Boolean(child.killed),
          code: child._aborted ? 'ABORT_ERR' : (code ?? null),
          signal: effectiveSig,
          cmd: cmdStr,
          stdout: outVal,
          stderr: errVal,
        });
        if (child._aborted) {
          err.name = 'AbortError';
        }
        cb(err, outVal, errVal);
      }
    });
  }
  return child;
};

childProcess.exec = function iosIshExec(command, options, callback) {
  let actualOpts = {};
  let cb = callback;
  if (typeof options === 'function') {
    cb = options;
  } else if (options && typeof options === 'object') {
    actualOpts = options;
  }
  return childProcess.execFile('/bin/sh', ['-c', String(command)], actualOpts, cb);
};

try {
  syncBuiltinESMExports();
} catch {}

// Flush V8 compile cache shortly after DSH finishes initial module graph loading.
setTimeout(() => {
  try {
    nodeModule.flushCompileCache?.();
  } catch {}
}, 8_000).unref?.();
