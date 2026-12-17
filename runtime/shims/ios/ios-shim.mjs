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
 * 4. `node:child_process` (`spawn`, `exec`, `execFile`) transparent delegation to the
 *    embedded `iSH-ARM64` Alpine Linux container (`spawnIshCommand`) so plugins calling
 *    standard `child_process` never crash with Darwin iOS `EPERM`.
 */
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
import { spawnIshCommand } from './ios-ish-rpc.mjs';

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

// 4. `node:child_process` -> iSH-ARM64 Alpine Linux delegation
function createIshChildProcess(argv, options = {}) {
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

  const stdinChunks = [];
  let stdinEnded = false;
  let remote = null;

  stdin.on('data', (c) => stdinChunks.push(Buffer.isBuffer(c) ? c : Buffer.from(c)));

  const launch = (stdinBuf) => {
    try {
      remote = spawnIshCommand({
        argv,
        cwd: options.cwd ? String(options.cwd) : process.cwd(),
        env: { ...process.env, ...(options.env || {}) },
        stdinData: stdinBuf,
        signal: options.signal,
        onStdout: (chunk) => stdout.write(chunk),
        onStderr: (chunk) => stderr.write(chunk),
      });
      remote.done.then(({ exitCode, signal }) => {
        child.exitCode = exitCode ?? 0;
        child.signalCode = signal ?? null;
        stdout.end();
        stderr.end();
        child.emit('exit', child.exitCode, child.signalCode);
        child.emit('close', child.exitCode, child.signalCode);
      });
    } catch (err) {
      process.nextTick(() => {
        child.emit('error', err);
        stdout.end();
        stderr.end();
        child.emit('close', 127, null);
      });
    }
  };

  // Start immediately if stdin is closed within 15ms, otherwise send buffered initial stdin.
  const timer = setTimeout(() => {
    if (!stdinEnded) {
      stdinEnded = true;
      launch(Buffer.concat(stdinChunks));
    }
  }, 15);
  timer.unref?.();

  stdin.once('end', () => {
    if (!stdinEnded) {
      stdinEnded = true;
      clearTimeout(timer);
      launch(Buffer.concat(stdinChunks));
    }
  });

  child.kill = (sig = 'SIGTERM') => {
    child.killed = true;
    if (remote) remote.kill(typeof sig === 'string' ? sig : 'SIGTERM');
    return true;
  };
  child.unref = () => child;
  child.ref = () => child;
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
      if (code === 0) {
        cb(null, outVal, errVal);
      } else {
        const err = Object.assign(new Error(`Command failed: ${file} (${code ?? sig})`), {
          code,
          signal: sig,
          stdout: outVal,
          stderr: errVal,
        });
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
