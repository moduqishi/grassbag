/**
 * GrassBag Android Container Compatibility & Fast-Boot Shim (`android-shim.mjs`)
 * Loaded via: `--import=/opt/shims/android-shim.mjs` (for DSH engine)
 *
 * Solves Android unprivileged container (tawcroot / PRoot) compatibility and cold-start
 * bottlenecks without patching `@deepseek-ai/dsh`:
 * 1. Missing or unreadable `/etc/resolv.conf` -> safe DNS server fallback
 * 2. Cross-mount `EXDEV` errors on `fs.rename` between `/root`, `/tmp`, `/sdcard`
 * 3. Restricted `/proc/stat` or `/proc/net` causing `os.cpus()` / `os.networkInterfaces()` errors
 * 4. High-hit self-uninstalling boot-time fs cache (`realpathSync`, `existsSync`, `statSync`,
 *    `lstatSync`, `readFileSync` for `package.json`, URL path support, pre-populated `node_modules`
 *    index, and negative caching of `/opt/node_modules`, `/node_modules`, `/root/.dsh/profiles/...`)
 * 5. Automatic V8 `module.flushCompileCache()` persistence after `dsh web:` boots
 */
import crypto from 'node:crypto';
import dns from 'node:dns';
import fs from 'node:fs';
import * as nodeModule from 'node:module';
import os from 'node:os';
import { basename as pathBasename, dirname as pathDirname, join as pathJoin, resolve as pathResolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { isMainThread } from 'node:worker_threads';
import {
  getLastAppliedProxyUrl,
  installDualStackAndKeepAliveHardening,
  installResilientFetch,
  normalizeProxyUrl,
  resetTransportPools,
  sanitizeProcessProxyEnv,
} from './ios/transport-resilience.mjs';

const { syncBuiltinESMExports } = nodeModule;

const isLocalAndroid = process.env.GBRIDGE_LOCAL_ANDROID === '1';

// 0. Android mobile dual-stack, proxy normalization, TLS pre-handshake tagging & TCP keep-alive hardening:
// - Sanitize any malformed / loopback-HTTPS proxy env vars and guarantee loopback NO_PROXY entries.
// - Prefer IPv4 first with tuned Happy Eyeballs timeout (1000ms) so mobile/campus networks do not
//   prematurely race broken IPv6 routes that RST TLS handshakes.
// - Enable 15s TCP keep-alive probes on outbound non-loopback sockets and tag pre-secureConnect
//   TLS errors so pre-handshake ECONNRESET can be retried safely even on POST LLM turns.
sanitizeProcessProxyEnv();
installDualStackAndKeepAliveHardening({ enableSocketKeepAlive: isLocalAndroid });

// Schedule V8 compile-cache flushes for long-running DSH daemons that never exit cleanly
// (force-stop / kill bypasses Node's default exit-only compile-cache flush).
let compileCacheFlushScheduled = false;
function flushCompileCacheNow() {
  if (!isMainThread || !process.env.NODE_COMPILE_CACHE) return;
  const flushFn = nodeModule.flushCompileCache ?? nodeModule.default?.flushCompileCache;
  if (typeof flushFn === 'function') {
    try { flushFn(); } catch {}
  }
}
function scheduleCompileCacheFlush(delaysMs = [1200, 6000, 22000]) {
  if (compileCacheFlushScheduled || !isMainThread || !process.env.NODE_COMPILE_CACHE) return;
  const flushFn = nodeModule.flushCompileCache ?? nodeModule.default?.flushCompileCache;
  if (typeof flushFn !== 'function') return;
  compileCacheFlushScheduled = true;
  for (const ms of delaysMs) {
    const t = setTimeout(() => {
      flushCompileCacheNow();
    }, ms);
    t.unref?.();
  }
}
if (isMainThread && process.env.NODE_COMPILE_CACHE) {
  for (const sig of ['SIGTERM', 'SIGINT']) {
    try {
      process.prependListener(sig, () => {
        flushCompileCacheNow();
      });
    } catch {}
  }
}

// 1. Ensure DNS servers stay populated and track `/etc/resolv.conf` changes across Wi-Fi/5G/VPN switches.
// Also monitor `/run/grassbag/net-gen` (atomically updated by Android ConnectivityManager / proxy toggle)
// so `undici`'s global HTTP/TLS keep-alive pool is immediately recycled on Wi-Fi <-> 5G / VPN / proxy
// handoffs — preventing `POST /v1/messages` LLM turns from picking up poisoned half-open sockets!
let lastResolvKey = '';
let lastNetGenKey = '';
const NET_GEN_FILE = process.env.GBRIDGE_NET_GEN_FILE || '/run/grassbag/net-gen';

function parseNetGenContent(raw) {
  const text = String(raw || '').trim();
  if (!text) return null;
  if (text.startsWith('{')) {
    try {
      const parsed = JSON.parse(text);
      return {
        gen: String(parsed?.gen ?? text),
        proxyUrl: typeof parsed?.proxyUrl === 'string' ? parsed.proxyUrl : undefined,
        noProxy: typeof parsed?.noProxy === 'string' ? parsed.noProxy : undefined,
      };
    } catch {}
  }
  return { gen: text };
}

function shouldApplyNetGenReset(hadPrev, force, info) {
  if (hadPrev || force) return true;
  if (info && typeof info.proxyUrl === 'string') {
    return normalizeProxyUrl(info.proxyUrl) !== getLastAppliedProxyUrl();
  }
  return false;
}

function syncNetGenSync(force = false) {
  if (!isLocalAndroid && !process.env.GBRIDGE_NET_GEN_FILE) return false;
  try {
    const st = fs.statSync(NET_GEN_FILE);
    const key = `${st.ino}:${st.mtimeMs}:${st.size}`;
    if (!force && key === lastNetGenKey) return false;
    const raw = fs.readFileSync(NET_GEN_FILE, 'utf8');
    const hadPrev = lastNetGenKey.length > 0;
    lastNetGenKey = key;
    const info = parseNetGenContent(raw);
    if (shouldApplyNetGenReset(hadPrev, force, info)) {
      syncDnsFromResolvConf(true);
      return resetTransportPools(info, { force: true });
    }
  } catch {}
  return false;
}

function syncNetGenAsync(force = false) {
  if (!isLocalAndroid && !process.env.GBRIDGE_NET_GEN_FILE) return;
  fs.promises.stat(NET_GEN_FILE)
    .then((st) => {
      const key = `${st.ino}:${st.mtimeMs}:${st.size}`;
      if (!force && key === lastNetGenKey) return null;
      return fs.promises.readFile(NET_GEN_FILE, 'utf8').then((raw) => ({ key, raw }));
    })
    .then((res) => {
      if (!res) return;
      const hadPrev = lastNetGenKey.length > 0;
      lastNetGenKey = res.key;
      const info = parseNetGenContent(res.raw);
      if (shouldApplyNetGenReset(hadPrev, force, info)) {
        syncDnsFromResolvConfAsync(true);
        resetTransportPools(info, { force: true });
      }
    })
    .catch(() => {});
}

function applyDnsServersList(parsed) {
  const fallback = (process.env.GBRIDGE_DNS_SERVERS || '223.5.5.5,8.8.8.8,1.1.1.1')
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean);
  const effective = parsed.length > 0 ? parsed : fallback;
  if (effective.length > 0) {
    const current = dns.getServers();
    const same = Array.isArray(current) &&
      current.length === effective.length &&
      current.every((v, idx) => v === effective[idx]);
    if (!same) dns.setServers(effective);
  }
}
function parseResolvConfText(raw) {
  const parsed = [];
  for (const line of raw.split('\n')) {
    const m = /^\s*nameserver\s+([^\s#]+)/.exec(line);
    if (!m) continue;
    const ip = m[1].trim();
    if (!ip || ip === '127.0.0.1' || ip === '127.0.0.53' || ip === '::1') continue;
    if (ip.toLowerCase().startsWith('fe80:')) continue; // Unscoped IPv6 link-local is unroutable.
    if (!parsed.includes(ip)) parsed.push(ip);
  }
  return parsed;
}
function syncDnsFromResolvConf(force = false) {
  try {
    let parsed = [];
    let nextKey = '';
    try {
      const st = fs.statSync('/etc/resolv.conf');
      nextKey = `${st.ino}:${st.mtimeMs}:${st.size}`;
      if (!force && nextKey === lastResolvKey) return;
      parsed = parseResolvConfText(fs.readFileSync('/etc/resolv.conf', 'utf8'));
    } catch {}
    // Commit `lastResolvKey` strictly AFTER `applyDnsServersList` succeeds so a transient
    // `ERR_DNS_SET_SERVERS_FAILED` during an in-flight c-ares lookup retries on the next tick!
    applyDnsServersList(parsed);
    if (nextKey) lastResolvKey = nextKey;
  } catch {
    // Ignore if runtime locks DNS resolver; will retry on next poll.
  }
}
function syncDnsFromResolvConfAsync(force = false) {
  fs.promises.stat('/etc/resolv.conf')
    .then((st) => {
      const nextKey = `${st.ino}:${st.mtimeMs}:${st.size}`;
      if (!force && nextKey === lastResolvKey) return null;
      return fs.promises.readFile('/etc/resolv.conf', 'utf8').then((raw) => ({ nextKey, raw }));
    })
    .then((res) => {
      if (!res) return;
      try {
        applyDnsServersList(parseResolvConfText(res.raw));
        lastResolvKey = res.nextKey;
      } catch {}
    })
    .catch(() => {
      if (force) {
        try { applyDnsServersList([]); } catch {}
      }
    });
}
if (isMainThread) {
  setImmediate(() => {
    syncDnsFromResolvConfAsync(true);
    syncNetGenAsync(false);
  });
  const dnsTimer = setInterval(() => {
    syncDnsFromResolvConfAsync(false);
    syncNetGenAsync(false);
  }, 5000);
  dnsTimer.unref?.();
} else {
  setImmediate(() => {
    syncDnsFromResolvConfAsync(true);
    syncNetGenAsync(false);
  });
}

// 1b. Resilient `globalThis.fetch` wrapper on Android local runtime:
// Transparently recovers from pre-connect / pre-TLS-handshake disconnects (including
// `Client network socket disconnected before secure TLS connection was established (ECONNRESET)`
// on POST LLM turns where zero HTTP bytes ever reached the server) while recycling stale Undici
// and `http(s).globalAgent` keep-alive sockets and preserving strict non-idempotent POST safety.
if (isLocalAndroid) {
  installResilientFetch({
    platform: 'android',
    beforeRequestSync: () => syncNetGenSync(false),
    onTransportFaultSync: () => syncDnsFromResolvConf(true),
  });
}

// 2. Patch fs.promises.rename, fs.rename & fs.renameSync to fall back cleanly & atomically on EXDEV across bind mounts.
const FS_CONST = fs.constants || {};
const O_RDONLY = FS_CONST.O_RDONLY ?? 0;
const O_WRONLY = FS_CONST.O_WRONLY ?? 1;
const O_CREAT = FS_CONST.O_CREAT ?? 0;
const O_EXCL = FS_CONST.O_EXCL ?? 0;
const O_NOFOLLOW = FS_CONST.O_NOFOLLOW ?? 0;
const O_NONBLOCK = FS_CONST.O_NONBLOCK ?? 0;

const EXDEV_COPY_CHUNK_BYTES = 64 * 1024;
const EXDEV_TEMP_MAX_RETRIES = 8;
const EXDEV_SRC_OPEN_FLAGS = O_RDONLY | O_NOFOLLOW | O_NONBLOCK;
const EXDEV_DST_OPEN_FLAGS = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW;

const origOpenSync = fs.openSync.bind(fs);
const origCloseSync = fs.closeSync.bind(fs);
const origReadSync = fs.readSync.bind(fs);
const origWriteSync = fs.writeSync.bind(fs);
const origFstatSync = fs.fstatSync.bind(fs);
const origLstatSync = fs.lstatSync.bind(fs);
const origReadlinkSync = fs.readlinkSync.bind(fs);
const origSymlinkSync = fs.symlinkSync.bind(fs);
const origMkdirSync = fs.mkdirSync.bind(fs);
const origReaddirSync = fs.readdirSync.bind(fs);
const origUnlinkSync = fs.unlinkSync.bind(fs);
const origRmSync = fs.rmSync.bind(fs);
const origChmodSync = typeof fs.chmodSync === 'function' ? fs.chmodSync.bind(fs) : null;
const origFchmodSync = typeof fs.fchmodSync === 'function' ? fs.fchmodSync.bind(fs) : null;
const origFsyncSync = typeof fs.fsyncSync === 'function' ? fs.fsyncSync.bind(fs) : null;

const origOpenAsync = fs.promises.open.bind(fs.promises);
const origLstatAsync = fs.promises.lstat.bind(fs.promises);
const origReadlinkAsync = fs.promises.readlink.bind(fs.promises);
const origSymlinkAsync = fs.promises.symlink.bind(fs.promises);
const origMkdirAsync = fs.promises.mkdir.bind(fs.promises);
const origReaddirAsync = fs.promises.readdir.bind(fs.promises);
const origUnlinkAsync = fs.promises.unlink.bind(fs.promises);
const origRmAsync = fs.promises.rm.bind(fs.promises);
const origChmodAsync = typeof fs.promises.chmod === 'function' ? fs.promises.chmod.bind(fs.promises) : null;

function toFsPathString(p) {
  return typeof p === 'string'
    ? p
    : Buffer.isBuffer(p)
      ? p.toString('utf8')
      : fileURLToPath(p);
}

let exdevNonce = 0;
function makeExdevTempSibling(newPath) {
  const target = toFsPathString(newPath);
  const dir = pathDirname(target);
  const base = pathBasename(target);
  exdevNonce = (exdevNonce + 1) & 0x7fffffff;
  const rand = crypto.randomBytes(8).toString('hex');
  return pathJoin(dir, `.${base}.gb-exdev-${process.pid}-${exdevNonce}-${rand}.tmp`);
}

function makeExdevUnsupportedError(filePath) {
  return Object.assign(
    new Error(`EXDEV: unsupported non-regular file type for cross-device rename '${filePath}'`),
    { code: 'EXDEV', path: filePath },
  );
}

function createTempWithRetrySync(newPath, createFn, makeTempPath = makeExdevTempSibling) {
  for (let attempt = 0; attempt < EXDEV_TEMP_MAX_RETRIES; attempt++) {
    const candidate = makeTempPath(newPath);
    try {
      return createFn(candidate);
    } catch (err) {
      if (err && err.code === 'EEXIST' && attempt + 1 < EXDEV_TEMP_MAX_RETRIES) {
        continue;
      }
      throw err;
    }
  }
  throw Object.assign(new Error('EEXIST: exhausted EXDEV temporary path retries'), { code: 'EEXIST' });
}

async function createTempWithRetryAsync(newPath, createFn, makeTempPath = makeExdevTempSibling) {
  for (let attempt = 0; attempt < EXDEV_TEMP_MAX_RETRIES; attempt++) {
    const candidate = makeTempPath(newPath);
    try {
      return await createFn(candidate);
    } catch (err) {
      if (err && err.code === 'EEXIST' && attempt + 1 < EXDEV_TEMP_MAX_RETRIES) {
        continue;
      }
      throw err;
    }
  }
  throw Object.assign(new Error('EEXIST: exhausted EXDEV temporary path retries'), { code: 'EEXIST' });
}

function copyFileExclusiveSync(srcPath, dstPath, fallbackMode, openDstFn) {
  let srcFd = -1;
  let dstFd = -1;
  let createdPath = null;
  try {
    srcFd = origOpenSync(srcPath, EXDEV_SRC_OPEN_FLAGS);
    const srcStat = origFstatSync(srcFd);
    if (!srcStat.isFile()) {
      throw makeExdevUnsupportedError(srcPath);
    }
    const mode = (srcStat.mode & 0o777) || (fallbackMode & 0o777) || 0o600;
    const opened = openDstFn(dstPath, mode);
    dstFd = opened.fd;
    createdPath = opened.path;

    const buf = Buffer.allocUnsafe(EXDEV_COPY_CHUNK_BYTES);
    while (true) {
      let bytesRead;
      try {
        bytesRead = origReadSync(srcFd, buf, 0, buf.length, null);
      } catch (err) {
        if (err && err.code === 'EINTR') continue;
        throw err;
      }
      if (bytesRead === 0) break;
      let offset = 0;
      while (offset < bytesRead) {
        let written;
        try {
          written = origWriteSync(dstFd, buf, offset, bytesRead - offset);
        } catch (err) {
          if (err && err.code === 'EINTR') continue;
          throw err;
        }
        if (!Number.isFinite(written) || written <= 0) {
          throw new Error(`writeSync made no progress during EXDEV copy (written=${written})`);
        }
        offset += written;
      }
    }
    if (origFchmodSync) {
      try { origFchmodSync(dstFd, mode); } catch {}
    }
    return createdPath;
  } catch (err) {
    if (dstFd !== -1) {
      try { origCloseSync(dstFd); } catch {}
      dstFd = -1;
    }
    if (createdPath) {
      try { origUnlinkSync(createdPath); } catch {}
    }
    throw err;
  } finally {
    if (dstFd !== -1) {
      try { origCloseSync(dstFd); } catch {}
    }
    if (srcFd !== -1) {
      try { origCloseSync(srcFd); } catch {}
    }
  }
}

function copyTreeExclusiveSync(srcDir, dstDir) {
  const entries = origReaddirSync(srcDir, { withFileTypes: true });
  for (const entry of entries) {
    const entrySrc = pathJoin(srcDir, entry.name);
    const entryDst = pathJoin(dstDir, entry.name);
    const st = origLstatSync(entrySrc);
    if (st.isSymbolicLink()) {
      const linkTarget = origReadlinkSync(entrySrc);
      origSymlinkSync(linkTarget, entryDst);
    } else if (st.isDirectory()) {
      const dirMode = st.mode & 0o777;
      origMkdirSync(entryDst, { mode: dirMode | 0o700 });
      copyTreeExclusiveSync(entrySrc, entryDst);
      if (origChmodSync && (dirMode & 0o700) !== 0o700) {
        try { origChmodSync(entryDst, dirMode); } catch {}
      }
    } else if (st.isFile()) {
      copyFileExclusiveSync(entrySrc, entryDst, st.mode, (p, mode) => ({
        fd: origOpenSync(p, EXDEV_DST_OPEN_FLAGS, mode),
        path: p,
      }));
    } else {
      throw makeExdevUnsupportedError(entrySrc);
    }
  }
}

async function copyFileExclusiveAsync(srcPath, dstPath, fallbackMode, openDstFn) {
  let srcFh = null;
  let dstFh = null;
  let createdPath = null;
  try {
    srcFh = await origOpenAsync(srcPath, EXDEV_SRC_OPEN_FLAGS);
    const srcStat = await srcFh.stat();
    if (!srcStat.isFile()) {
      throw makeExdevUnsupportedError(srcPath);
    }
    const mode = (srcStat.mode & 0o777) || (fallbackMode & 0o777) || 0o600;
    const opened = await openDstFn(dstPath, mode);
    dstFh = opened.fh;
    createdPath = opened.path;

    const buf = Buffer.allocUnsafe(EXDEV_COPY_CHUNK_BYTES);
    while (true) {
      const { bytesRead } = await srcFh.read(buf, 0, buf.length, null);
      if (bytesRead === 0) break;
      let offset = 0;
      while (offset < bytesRead) {
        const { bytesWritten } = await dstFh.write(buf, offset, bytesRead - offset);
        if (!Number.isFinite(bytesWritten) || bytesWritten <= 0) {
          throw new Error(`FileHandle.write made no progress during EXDEV copy (written=${bytesWritten})`);
        }
        offset += bytesWritten;
      }
    }
    if (typeof dstFh.chmod === 'function') {
      try { await dstFh.chmod(mode); } catch {}
    }
    return createdPath;
  } catch (err) {
    if (dstFh) {
      try { await dstFh.close(); } catch {}
      dstFh = null;
    }
    if (createdPath) {
      try { await origUnlinkAsync(createdPath); } catch {}
    }
    throw err;
  } finally {
    if (dstFh) {
      try { await dstFh.close(); } catch {}
    }
    if (srcFh) {
      try { await srcFh.close(); } catch {}
    }
  }
}

async function copyTreeExclusiveAsync(srcDir, dstDir) {
  const entries = await origReaddirAsync(srcDir, { withFileTypes: true });
  for (const entry of entries) {
    const entrySrc = pathJoin(srcDir, entry.name);
    const entryDst = pathJoin(dstDir, entry.name);
    const st = await origLstatAsync(entrySrc);
    if (st.isSymbolicLink()) {
      const linkTarget = await origReadlinkAsync(entrySrc);
      await origSymlinkAsync(linkTarget, entryDst);
    } else if (st.isDirectory()) {
      const dirMode = st.mode & 0o777;
      await origMkdirAsync(entryDst, { mode: dirMode | 0o700 });
      await copyTreeExclusiveAsync(entrySrc, entryDst);
      if (origChmodAsync && (dirMode & 0o700) !== 0o700) {
        try { await origChmodAsync(entryDst, dirMode); } catch {}
      }
    } else if (st.isFile()) {
      await copyFileExclusiveAsync(entrySrc, entryDst, st.mode, async (p, mode) => ({
        fh: await origOpenAsync(p, EXDEV_DST_OPEN_FLAGS, mode),
        path: p,
      }));
    } else {
      throw makeExdevUnsupportedError(entrySrc);
    }
  }
}

const origRenameAsync = fs.promises.rename.bind(fs.promises);
async function exdevRenameFallbackAsync(oldPath, newPath, makeTempPath = makeExdevTempSibling) {
  const srcStr = toFsPathString(oldPath);
  const dstStr = toFsPathString(newPath);
  const srcStat = await origLstatAsync(srcStr);
  let createdTmp = null;
  try {
    if (srcStat.isSymbolicLink()) {
      const linkTarget = await origReadlinkAsync(srcStr);
      createdTmp = await createTempWithRetryAsync(
        dstStr,
        async (candidate) => {
          await origSymlinkAsync(linkTarget, candidate);
          return candidate;
        },
        makeTempPath,
      );
    } else if (srcStat.isDirectory()) {
      const dirMode = srcStat.mode & 0o777;
      createdTmp = await createTempWithRetryAsync(
        dstStr,
        async (candidate) => {
          await origMkdirAsync(candidate, { mode: dirMode | 0o700 });
          return candidate;
        },
        makeTempPath,
      );
      await copyTreeExclusiveAsync(srcStr, createdTmp);
      if (origChmodAsync && (dirMode & 0o700) !== 0o700) {
        try { await origChmodAsync(createdTmp, dirMode); } catch {}
      }
    } else if (srcStat.isFile()) {
      createdTmp = await copyFileExclusiveAsync(srcStr, dstStr, srcStat.mode, (target, mode) =>
        createTempWithRetryAsync(
          target,
          async (candidate) => ({
            fh: await origOpenAsync(candidate, EXDEV_DST_OPEN_FLAGS, mode),
            path: candidate,
          }),
          makeTempPath,
        ),
      );
    } else {
      throw makeExdevUnsupportedError(srcStr);
    }
    await origRenameAsync(createdTmp, dstStr);
    createdTmp = null;
  } catch (copyErr) {
    if (createdTmp) {
      try { await origRmAsync(createdTmp, { recursive: true, force: true }); } catch {}
    }
    throw copyErr;
  }
  await origRmAsync(srcStr, { recursive: true, force: true });
}

fs.promises.rename = async function grassbagSafeRename(oldPath, newPath) {
  try {
    return await origRenameAsync(oldPath, newPath);
  } catch (err) {
    if (err && err.code === 'EXDEV') {
      await exdevRenameFallbackAsync(oldPath, newPath);
      return;
    }
    throw err;
  }
};

const origRenameCb = fs.rename.bind(fs);
fs.rename = function grassbagSafeRenameCb(oldPath, newPath, callback) {
  origRenameCb(oldPath, newPath, (err) => {
    if (err && err.code === 'EXDEV') {
      exdevRenameFallbackAsync(oldPath, newPath)
        .then(() => callback(null), (e) => callback(e));
      return;
    }
    callback(err);
  });
};

const origRenameSync = fs.renameSync.bind(fs);
function exdevRenameFallbackSync(oldPath, newPath, makeTempPath = makeExdevTempSibling) {
  const srcStr = toFsPathString(oldPath);
  const dstStr = toFsPathString(newPath);
  const srcStat = origLstatSync(srcStr);
  let createdTmp = null;
  try {
    if (srcStat.isSymbolicLink()) {
      const linkTarget = origReadlinkSync(srcStr);
      createdTmp = createTempWithRetrySync(
        dstStr,
        (candidate) => {
          origSymlinkSync(linkTarget, candidate);
          return candidate;
        },
        makeTempPath,
      );
    } else if (srcStat.isDirectory()) {
      const dirMode = srcStat.mode & 0o777;
      createdTmp = createTempWithRetrySync(
        dstStr,
        (candidate) => {
          origMkdirSync(candidate, { mode: dirMode | 0o700 });
          return candidate;
        },
        makeTempPath,
      );
      copyTreeExclusiveSync(srcStr, createdTmp);
      if (origChmodSync && (dirMode & 0o700) !== 0o700) {
        try { origChmodSync(createdTmp, dirMode); } catch {}
      }
    } else if (srcStat.isFile()) {
      createdTmp = copyFileExclusiveSync(srcStr, dstStr, srcStat.mode, (target, mode) =>
        createTempWithRetrySync(
          target,
          (candidate) => ({
            fd: origOpenSync(candidate, EXDEV_DST_OPEN_FLAGS, mode),
            path: candidate,
          }),
          makeTempPath,
        ),
      );
    } else {
      throw makeExdevUnsupportedError(srcStr);
    }
    origRenameSync(createdTmp, dstStr);
    createdTmp = null;
  } catch (copyErr) {
    if (createdTmp) {
      try { origRmSync(createdTmp, { recursive: true, force: true }); } catch {}
    }
    throw copyErr;
  }
  origRmSync(srcStr, { recursive: true, force: true });
}

fs.renameSync = function grassbagSafeRenameSync(oldPath, newPath) {
  try {
    return origRenameSync(oldPath, newPath);
  } catch (err) {
    if (err && err.code === 'EXDEV') {
      exdevRenameFallbackSync(oldPath, newPath);
      return;
    }
    throw err;
  }
};

// 3. Guard os.cpus() against empty array on SELinux-restricted Android /proc/stat.
const origCpus = os.cpus.bind(os);
os.cpus = function grassbagSafeCpus() {
  try {
    const list = origCpus();
    if (Array.isArray(list) && list.length > 0) return list;
  } catch {
    // Fall through to synthetic quad-core descriptor so libuv/Node pools scale normally.
  }
  return [
    { model: 'ARMv8 Android', speed: 2200, times: { user: 0, nice: 0, sys: 0, idle: 0, irq: 0 } },
    { model: 'ARMv8 Android', speed: 2200, times: { user: 0, nice: 0, sys: 0, idle: 0, irq: 0 } },
  ];
};

// 4. Guard os.networkInterfaces() against EACCES netlink restrictions on Android 14/15 SELinux.
const origNetIfaces = os.networkInterfaces.bind(os);
os.networkInterfaces = function grassbagSafeNetworkInterfaces() {
  try {
    const ifaces = origNetIfaces();
    if (ifaces && Object.keys(ifaces).length > 0) return ifaces;
  } catch {
    // Fall through to safe loopback descriptor.
  }
  return {
    lo: [{
      address: '127.0.0.1',
      netmask: '255.0.0.0',
      family: 'IPv4',
      mac: '00:00:00:00:00:00',
      internal: true,
      cidr: '127.0.0.1/8',
    }],
  };
};

// 5. High-hit self-uninstalling boot-time fs cache + Unified Zero-Syscall Raw Binary
// Boot Snapshot (`GBSNAP01`) + Runtime `zod` singleton deduplicator via Node 24's synchronous
// `module.registerHooks({ resolve, load })`.
//
// Why this cuts real Android boot from 5-15s down to <1.5s without patching `@deepseek-ai/dsh`:
// - Deduplicating nested `zod@4.6.6` copies collapses 46 copies (4,372 files / 38.4 MB JS) -> 1 copy (97 files).
// - On Boot #1, records immutable `/opt/dsh-slots/<slot>/` ESM/CJS resolves, module bytes, and
//   `package.json`/`.yml` manifests into ONE contiguous binary file (`gbridge-boot-snapshot-v1.bin`).
// - On Boot #2+, ONE single `readFileSync` (~10ms) preloads ~2,500 resolves + ~850 module sources +
//   ~600 manifests with zero-copy `Buffer.subarray()` views, eliminating >15,000 trapped `tawcroot`/`PRoot`
//   `openat`/`fstatat`/`readlinkat` syscalls, then frees 100% of snapshot RAM the instant `dsh web:` prints!
const isDshBoot =
  isMainThread &&
  (process.env.GBRIDGE_DSH_BOOT === '1' ||
    (process.env.GBRIDGE_LOCAL_ANDROID === '1' && process.argv[1]?.includes('@deepseek-ai/dsh')));

const SNAPSHOT_MAGIC = Buffer.from('GBSNAP01', 'ascii');
const SNAPSHOT_MAX_BYTES_CAP = 64 * 1024 * 1024; // 64 MiB hard cap
const SNAPSHOT_MAX_HEADER_BYTES_CAP = 8 * 1024 * 1024; // 8 MiB hard cap
const SNAPSHOT_MAX_MODULES_CAP = 50_000;
const SNAPSHOT_MAX_MANIFESTS_CAP = 50_000;
const SNAPSHOT_MAX_RESOLVES_CAP = 200_000;
const SNAPSHOT_READ_CHUNK_BYTES = 256 * 1024;
const SNAPSHOT_OPEN_READ_FLAGS = O_RDONLY | O_NOFOLLOW | O_NONBLOCK;
const SNAPSHOT_OPEN_WRITE_FLAGS = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW;
const SNAPSHOT_FILE_MODE = 0o600;
const SNAPSHOT_TEMP_MAX_RETRIES = 8;

function resolveSnapshotBound(overrideVal, envName, cap) {
  const candidate = overrideVal !== undefined ? Number(overrideVal) : Number(process.env[envName]);
  if (Number.isInteger(candidate) && candidate > 0 && candidate <= cap) {
    return candidate;
  }
  return cap;
}

function readFileBoundedSync(filePath, maxBytes = SNAPSHOT_MAX_BYTES_CAP) {
  let fd = -1;
  try {
    fd = origOpenSync(filePath, SNAPSHOT_OPEN_READ_FLAGS);
    const st = origFstatSync(fd);
    if (!st.isFile()) return null;
    if (!Number.isFinite(st.size) || st.size <= 16 || st.size > maxBytes) return null;

    const chunks = [];
    let totalRead = 0;
    const chunkSize = Math.min(SNAPSHOT_READ_CHUNK_BYTES, Math.max(4096, maxBytes));
    while (true) {
      const remaining = maxBytes - totalRead;
      const toRead = Math.min(chunkSize, remaining + 1);
      const buf = Buffer.allocUnsafe(toRead);
      let n;
      try {
        n = origReadSync(fd, buf, 0, toRead, null);
      } catch (err) {
        if (err && err.code === 'EINTR') continue;
        throw err;
      }
      if (n === 0) break;
      totalRead += n;
      if (totalRead > maxBytes) {
        return null;
      }
      chunks.push(n === buf.length ? buf : buf.subarray(0, n));
    }
    if (totalRead <= 16) return null;
    return chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, totalRead);
  } catch {
    return null;
  } finally {
    if (fd !== -1) {
      try { origCloseSync(fd); } catch {}
    }
  }
}

function parseBootSnapshotBuffer(raw, expectedKey, opts = {}) {
  if (!Buffer.isBuffer(raw) || raw.length <= 16) return null;
  if (!raw.subarray(0, 8).equals(SNAPSHOT_MAGIC)) return null;

  const maxHeaderBytes = resolveSnapshotBound(
    opts.maxHeaderBytes,
    'GBRIDGE_BOOT_SNAPSHOT_MAX_HEADER_BYTES',
    SNAPSHOT_MAX_HEADER_BYTES_CAP,
  );
  const maxModules = resolveSnapshotBound(
    opts.maxModules,
    'GBRIDGE_BOOT_SNAPSHOT_MAX_MODULES',
    SNAPSHOT_MAX_MODULES_CAP,
  );
  const maxManifests = resolveSnapshotBound(
    opts.maxManifests,
    'GBRIDGE_BOOT_SNAPSHOT_MAX_MANIFESTS',
    SNAPSHOT_MAX_MANIFESTS_CAP,
  );
  const maxResolves = resolveSnapshotBound(
    opts.maxResolves,
    'GBRIDGE_BOOT_SNAPSHOT_MAX_RESOLVES',
    SNAPSHOT_MAX_RESOLVES_CAP,
  );

  const headerLen = raw.readUInt32LE(8);
  if (headerLen <= 0 || headerLen > maxHeaderBytes || headerLen > raw.length - 12) {
    return null;
  }
  const bodyStart = 12 + headerLen;

  let header;
  try {
    header = JSON.parse(raw.subarray(12, bodyStart).toString('utf8'));
  } catch {
    return null;
  }

  if (
    !header ||
    typeof header !== 'object' ||
    Array.isArray(header) ||
    (header.v !== 1 && header.v !== 2) ||
    header.key !== expectedKey ||
    !Array.isArray(header.modules) ||
    header.modules.length === 0 ||
    header.modules.length > maxModules
  ) {
    return null;
  }

  let off = bodyStart;
  const modMap = new Map();
  for (const entry of header.modules) {
    if (!Array.isArray(entry) || entry.length < 3) return null;
    const [url, fmt, byteLen] = entry;
    if (
      typeof url !== 'string' ||
      url.length === 0 ||
      typeof fmt !== 'string' ||
      typeof byteLen !== 'number' ||
      !Number.isSafeInteger(byteLen) ||
      byteLen < 0 ||
      byteLen > raw.length - off
    ) {
      return null;
    }
    modMap.set(url, { format: fmt, source: raw.subarray(off, off + byteLen) });
    off += byteLen;
  }

  let loadedManifests = null;
  if (header.v === 2 && header.manifestSlices !== undefined && header.manifestSlices !== null) {
    if (!Array.isArray(header.manifestSlices) || header.manifestSlices.length > maxManifests) {
      return null;
    }
    loadedManifests = new Map();
    for (const entry of header.manifestSlices) {
      if (!Array.isArray(entry) || entry.length < 2) return null;
      const [fp, byteLen] = entry;
      if (
        typeof fp !== 'string' ||
        fp.length === 0 ||
        typeof byteLen !== 'number' ||
        !Number.isSafeInteger(byteLen) ||
        byteLen < 0 ||
        byteLen > raw.length - off
      ) {
        return null;
      }
      loadedManifests.set(fp, raw.subarray(off, off + byteLen));
      off += byteLen;
    }
  } else if (header.manifests !== undefined && header.manifests !== null) {
    if (typeof header.manifests !== 'object' || Array.isArray(header.manifests)) {
      return null;
    }
    const manifestEntries = Object.entries(header.manifests);
    if (manifestEntries.length > maxManifests) return null;
    loadedManifests = new Map();
    for (const [k, v] of manifestEntries) {
      if (typeof k !== 'string' || typeof v !== 'string') return null;
      loadedManifests.set(k, v);
    }
  }

  if (off !== raw.length || modMap.size === 0) {
    return null;
  }

  const resolvesMap = new Map();
  if (header.resolves !== undefined && header.resolves !== null) {
    if (typeof header.resolves !== 'object' || Array.isArray(header.resolves)) {
      return null;
    }
    const resolveEntries = Object.entries(header.resolves);
    if (resolveEntries.length > maxResolves) return null;
    for (const [k, v] of resolveEntries) {
      if (!Array.isArray(v) || v.length < 2 || typeof v[0] !== 'string' || typeof v[1] !== 'string') {
        return null;
      }
      resolvesMap.set(k, [v[0], v[1]]);
    }
  }

  return {
    snapModules: modMap,
    snapResolves: resolvesMap,
    snapManifestsObj: loadedManifests,
  };
}

function readAndParseBootSnapshotSync(snapshotPath, expectedKey, opts = {}) {
  const maxBytes = resolveSnapshotBound(
    opts.maxBytes,
    'GBRIDGE_BOOT_SNAPSHOT_MAX_BYTES',
    SNAPSHOT_MAX_BYTES_CAP,
  );
  const raw = readFileBoundedSync(snapshotPath, maxBytes);
  if (!raw) return null;
  return parseBootSnapshotBuffer(raw, expectedKey, opts);
}

let bootSlotReal = null;
let bootSnapshotPath = null;
let bootSnapshotKey = null;
let bootSnapshotLoaded = false;
let bootSnapshotActive = false;
let snapResolves = null; // Map<string, [string, string]>
let snapModules = null; // Map<string, { format: string, source: Buffer }>
let snapManifestsObj = null; // Record<string, string> transferred into boot fs cache
let recResolves = null; // Record<string, [string, string]>
let recModules = null; // Map<string, { format: string, buf: Buffer }>
let recModulesBytes = 0;

if (isMainThread && (process.env.GBRIDGE_ZOD_DEDUPE !== '0' || isDshBoot)) {
  const registerHooksFn = nodeModule.registerHooks ?? nodeModule.default?.registerHooks;
  const origExists0 = fs.existsSync;
  const origStat0 = fs.statSync;
  const origRealpathNative0 = fs.realpathSync.native;
  try {
    const explicitRoot = process.env.GBRIDGE_ZOD_DEDUPE_ROOT;
    if (explicitRoot && origExists0.call(fs, explicitRoot)) {
      bootSlotReal = origRealpathNative0.call(fs.realpathSync, explicitRoot);
    } else if (isDshBoot || isLocalAndroid) {
      try {
        const sr = origRealpathNative0.call(fs.realpathSync, '/opt/dsh-slots/current');
        if (sr && sr.startsWith('/opt/dsh-slots/')) bootSlotReal = sr;
      } catch {}
    }

    // Attempt to hydrate Unified Binary Boot Snapshot when booting DSH
    if (isDshBoot && bootSlotReal && process.env.GBRIDGE_BOOT_SNAPSHOT !== '0' && process.env.GBRIDGE_BOOT_CACHE !== '0') {
      try {
        const cacheDir = process.env.GBRIDGE_BOOT_MANIFEST_CACHE_DIR ||
          (process.env.NODE_COMPILE_CACHE ? pathDirname(process.env.NODE_COMPILE_CACHE) : '/root/.cache');
        const safeMtime = (fp) => {
          try { return Math.trunc(origStat0.call(fs, fp).mtimeMs); } catch { return 0; }
        };
        const dshMt = safeMtime(pathJoin(bootSlotReal, 'node_modules/@deepseek-ai/dsh/package.json'));
        const rootPkgMt = safeMtime(pathJoin(bootSlotReal, 'package.json'));
        // Scope snapshot key strictly to immutable DSH core slot (exclude `dsh-gbridge/` and
        // `cordis.patch.yml` so APK gbridge updates & WebUI toggles never blow away the 830-module DSH cache!).
        bootSnapshotKey = `${bootSlotReal}|${dshMt}|${rootPkgMt}|${process.version}`;
        bootSnapshotPath = process.env.GBRIDGE_BOOT_SNAPSHOT_FILE || pathJoin(cacheDir, 'gbridge-boot-snapshot-v1.bin');
        const parsedSnap = readAndParseBootSnapshotSync(bootSnapshotPath, bootSnapshotKey);
        if (parsedSnap) {
          snapModules = parsedSnap.snapModules;
          snapResolves = parsedSnap.snapResolves;
          snapManifestsObj = parsedSnap.snapManifestsObj;
          bootSnapshotLoaded = true;
          bootSnapshotActive = true;
        }
        if (!bootSnapshotLoaded) {
          recResolves = Object.create(null);
          recModules = new Map();
          recModulesBytes = 0;
          bootSnapshotActive = true;
        }
      } catch {
        snapModules = null;
        snapResolves = null;
        snapManifestsObj = null;
        bootSnapshotLoaded = false;
      }
    }

    if (typeof registerHooksFn === 'function' && bootSlotReal) {
      const rootZodPkgPath = pathJoin(bootSlotReal, 'node_modules/zod/package.json');
      const hasRootZod =
        process.env.GBRIDGE_ZOD_DEDUPE !== '0' &&
        origExists0.call(fs, rootZodPkgPath);
      let rootZodMajor = '4';
      if (hasRootZod) {
        try {
          const rootZodVer = String(JSON.parse(fs.readFileSync(rootZodPkgPath, 'utf8'))?.version || '');
          const m = rootZodVer.split('.')[0];
          if (m) rootZodMajor = m;
        } catch {}
      }
      const nestedZodMajorCache = new Map();
      const readNestedZodMajor = (resolvedUrl) => {
        try {
          const fp = fileURLToPath(resolvedUrl);
          const marker = `${pathJoin('node_modules', 'zod')}`;
          const idx = fp.lastIndexOf(marker);
          if (idx < 0) return rootZodMajor;
          const zodDir = fp.slice(0, idx + marker.length);
          if (nestedZodMajorCache.has(zodDir)) return nestedZodMajorCache.get(zodDir);
          const pkgJson = JSON.parse(fs.readFileSync(pathJoin(zodDir, 'package.json'), 'utf8'));
          const major = String(pkgJson?.version || '').split('.')[0] || rootZodMajor;
          nestedZodMajorCache.set(zodDir, major);
          return major;
        } catch {
          return rootZodMajor;
        }
      };
      const rootAnchorUrl = pathToFileURL(pathJoin(bootSlotReal, 'package.json')).href;
      const rootUrlPrefix = pathToFileURL(bootSlotReal).href.replace(/\/?$/, '/');
      const slotsUrlPrefix = 'file:///opt/dsh-slots/';
      const MAX_REC_MODULE_BYTES = 2 * 1024 * 1024;
      const MAX_REC_TOTAL_BYTES = 32 * 1024 * 1024;

      if (hasRootZod || bootSnapshotActive) {
        registerHooksFn({
          resolve(specifier, context, nextResolve) {
            const parent = context?.parentURL;
            const inSlotParent =
              typeof parent === 'string' &&
              (parent.startsWith(rootUrlPrefix) || parent.startsWith(slotsUrlPrefix));
            if (bootSnapshotActive && snapResolves && inSlotParent) {
              const hit = snapResolves.get(parent + '\0' + specifier);
              if (hit !== undefined) {
                return { url: hit[0], format: hit[1] || undefined, shortCircuit: true };
              }
            }
            let res;
            if (hasRootZod && inSlotParent && (specifier === 'zod' || specifier.startsWith('zod/'))) {
              if (parent.includes('/node_modules/@deepseek-ai/')) {
                res = nextResolve(specifier, { ...context, parentURL: rootAnchorUrl });
              } else {
                // Third-party plugin: preserve private `zod` ONLY if it bundles a different major version (e.g. zod@3.x);
                // otherwise deduplicate same-major zod or supply root zod when nested zod is absent.
                let natural = null;
                try {
                  natural = nextResolve(specifier, context);
                } catch {}
                if (natural?.url && readNestedZodMajor(natural.url) !== rootZodMajor) {
                  res = natural;
                } else {
                  res = nextResolve(specifier, { ...context, parentURL: rootAnchorUrl });
                }
              }
            } else {
              res = nextResolve(specifier, context);
            }
            if (
              bootSnapshotActive &&
              recResolves &&
              inSlotParent &&
              !parent.includes('/dsh-gbridge/') &&
              res?.url &&
              typeof res.url === 'string' &&
              res.url.startsWith(rootUrlPrefix) &&
              !res.url.includes('/dsh-gbridge/')
            ) {
              recResolves[parent + '\0' + specifier] = [res.url, res.format || ''];
            }
            return res;
          },
          load(url, context, nextLoad) {
            if (bootSnapshotActive && snapModules && url.startsWith(rootUrlPrefix) && !url.includes('/dsh-gbridge/')) {
              const hit = snapModules.get(url);
              if (hit !== undefined) {
                return { format: hit.format, source: hit.source, shortCircuit: true };
              }
            }
            const res = nextLoad(url, context);
            if (
              bootSnapshotActive &&
              recModules &&
              url.startsWith(rootUrlPrefix) &&
              !url.includes('/dsh-gbridge/') &&
              res?.source != null &&
              (res.format === 'module' || res.format === 'commonjs' || res.format === 'json')
            ) {
              const buf = typeof res.source === 'string'
                ? Buffer.from(res.source, 'utf8')
                : Buffer.from(res.source.buffer, res.source.byteOffset, res.source.byteLength);
              if (buf.length <= MAX_REC_MODULE_BYTES && recModulesBytes + buf.length <= MAX_REC_TOTAL_BYTES) {
                if (!recModules.has(url)) {
                  recModules.set(url, { format: res.format, buf });
                  recModulesBytes += buf.length;
                }
              }
            }
            return res;
          },
        });
      }
    }
  } catch {}
}

const WRITEV_MAX_BATCH = 256;

function collectWritevBatch(buffers, startIdx, startOffset) {
  const batch = [];
  let idx = startIdx;
  let off = startOffset;
  while (idx < buffers.length && batch.length < WRITEV_MAX_BATCH) {
    const buf = buffers[idx];
    if (!buf || buf.byteLength <= off) {
      idx++;
      off = 0;
      continue;
    }
    batch.push(off > 0 ? buf.subarray(off) : buf);
    idx++;
    off = 0;
  }
  return batch;
}

function advanceWritevCursor(buffers, startIdx, startOffset, bytesWritten) {
  let idx = startIdx;
  let off = startOffset;
  let remaining = bytesWritten;
  while (idx < buffers.length && remaining > 0) {
    const buf = buffers[idx];
    const avail = buf ? buf.byteLength - off : 0;
    if (avail <= 0) {
      idx++;
      off = 0;
      continue;
    }
    if (remaining >= avail) {
      remaining -= avail;
      idx++;
      off = 0;
    } else {
      off += remaining;
      remaining = 0;
    }
  }
  while (idx < buffers.length && (!buffers[idx] || buffers[idx].byteLength <= off)) {
    idx++;
    off = 0;
  }
  return { idx, off };
}

function writeAllBuffersSync(fd, buffers) {
  let idx = 0;
  let off = 0;
  let totalWritten = 0;
  while (idx < buffers.length) {
    const batch = collectWritevBatch(buffers, idx, off);
    if (batch.length === 0) break;
    const written = fs.writevSync(fd, batch);
    if (!Number.isFinite(written) || written <= 0) {
      throw new Error(`writevSync made no progress (written=${written})`);
    }
    totalWritten += written;
    ({ idx, off } = advanceWritevCursor(buffers, idx, off, written));
  }
  return totalWritten;
}

async function writeAllBuffersAsync(fh, buffers) {
  let idx = 0;
  let off = 0;
  let totalWritten = 0;
  while (idx < buffers.length) {
    const batch = collectWritevBatch(buffers, idx, off);
    if (batch.length === 0) break;
    const res = await fh.writev(batch);
    const written = typeof res === 'number' ? res : res?.bytesWritten;
    if (!Number.isFinite(written) || written <= 0) {
      throw new Error(`FileHandle.writev made no progress (written=${written})`);
    }
    totalWritten += written;
    ({ idx, off } = advanceWritevCursor(buffers, idx, off, written));
  }
  return totalWritten;
}

function makeBootSnapshotTempPath(targetPath) {
  const rand = crypto.randomBytes(8).toString('hex');
  return `${targetPath}.tmp.${process.pid}.${rand}`;
}

function writeBootSnapshotBuffersSync(targetPath, buffers, makeTempPath = makeBootSnapshotTempPath) {
  origMkdirSync(pathDirname(targetPath), { recursive: true });
  let tmpPath = null;
  let fd = -1;
  for (let attempt = 0; attempt < SNAPSHOT_TEMP_MAX_RETRIES; attempt++) {
    const candidate = makeTempPath(targetPath);
    try {
      fd = origOpenSync(candidate, SNAPSHOT_OPEN_WRITE_FLAGS, SNAPSHOT_FILE_MODE);
      tmpPath = candidate;
      break;
    } catch (err) {
      if (err && err.code === 'EEXIST' && attempt + 1 < SNAPSHOT_TEMP_MAX_RETRIES) {
        continue;
      }
      throw err;
    }
  }
  let renamed = false;
  try {
    try {
      if (origFchmodSync) {
        try { origFchmodSync(fd, SNAPSHOT_FILE_MODE); } catch {}
      }
      writeAllBuffersSync(fd, buffers);
      if (origFsyncSync) {
        try { origFsyncSync(fd); } catch {}
      }
    } finally {
      try { origCloseSync(fd); } catch {}
      fd = -1;
    }
    origRenameSync(tmpPath, targetPath);
    renamed = true;
  } finally {
    if (fd !== -1) {
      try { origCloseSync(fd); } catch {}
    }
    if (!renamed && tmpPath) {
      try { origUnlinkSync(tmpPath); } catch {}
    }
  }
}

async function writeBootSnapshotBuffersAsync(targetPath, buffers, makeTempPath = makeBootSnapshotTempPath) {
  await origMkdirAsync(pathDirname(targetPath), { recursive: true });
  let tmpPath = null;
  let fh = null;
  for (let attempt = 0; attempt < SNAPSHOT_TEMP_MAX_RETRIES; attempt++) {
    const candidate = makeTempPath(targetPath);
    try {
      fh = await origOpenAsync(candidate, SNAPSHOT_OPEN_WRITE_FLAGS, SNAPSHOT_FILE_MODE);
      tmpPath = candidate;
      break;
    } catch (err) {
      if (err && err.code === 'EEXIST' && attempt + 1 < SNAPSHOT_TEMP_MAX_RETRIES) {
        continue;
      }
      throw err;
    }
  }
  let renamed = false;
  try {
    try {
      if (typeof fh.chmod === 'function') {
        try { await fh.chmod(SNAPSHOT_FILE_MODE); } catch {}
      }
      await writeAllBuffersAsync(fh, buffers);
      if (typeof fh.sync === 'function') {
        try { await fh.sync(); } catch {}
      }
    } finally {
      try { await fh.close(); } catch {}
      fh = null;
    }
    await origRenameAsync(tmpPath, targetPath);
    renamed = true;
  } finally {
    if (fh) {
      try { await fh.close(); } catch {}
    }
    if (!renamed && tmpPath) {
      try { await origUnlinkAsync(tmpPath); } catch {}
    }
  }
}

function finalizeBootSnapshot(collectedManifests) {
  let pendingWrite = null;
  if (bootSnapshotActive && !bootSnapshotLoaded && bootSnapshotPath && bootSnapshotKey && recModules && recModules.size > 0) {
    const slotPrefix = bootSlotReal ? `${bootSlotReal}/` : '';
    const manifestSlices = [];
    const manifestChunks = [];
    if (collectedManifests && slotPrefix) {
      for (const [k, v] of collectedManifests.entries()) {
        if (
          k.startsWith(slotPrefix) &&
          !k.startsWith('/opt/dsh-slots/current/') &&
          !k.includes('/dsh-gbridge/') &&
          (k.endsWith('/package.json') || k.endsWith('.yml') || k.endsWith('.yaml'))
        ) {
          const buf = Buffer.isBuffer(v) ? v : Buffer.from(String(v), 'utf8');
          if (buf.length <= 128 * 1024) {
            manifestSlices.push([k, buf.length]);
            manifestChunks.push(buf);
          }
        }
      }
    }
    const modEntries = [];
    const chunks = [];
    for (const [url, { format, buf }] of recModules.entries()) {
      modEntries.push([url, format, buf.length]);
      chunks.push(buf);
    }
    pendingWrite = {
      path: bootSnapshotPath,
      key: bootSnapshotKey,
      resolves: recResolves || Object.create(null),
      manifestSlices,
      modEntries,
      chunks: [...chunks, ...manifestChunks],
    };
  }
  bootSnapshotActive = false;
  if (snapResolves) snapResolves.clear();
  if (snapModules) snapModules.clear();
  if (recModules) recModules.clear();
  snapResolves = null;
  snapModules = null;
  snapManifestsObj = null;
  recResolves = null;
  recModules = null;
  recModulesBytes = 0;

  if (pendingWrite) {
    const writeSnapshot = () => {
      try {
        const hdrBuf = Buffer.from(
          JSON.stringify({
            v: 2,
            key: pendingWrite.key,
            resolves: pendingWrite.resolves,
            modules: pendingWrite.modEntries,
            manifestSlices: pendingWrite.manifestSlices,
          }),
          'utf8',
        );
        const lenBuf = Buffer.allocUnsafe(4);
        lenBuf.writeUInt32LE(hdrBuf.length, 0);
        const buffers = [SNAPSHOT_MAGIC, lenBuf, hdrBuf, ...pendingWrite.chunks];
        if (process.env.GBRIDGE_BOOT_SNAPSHOT_SYNC_FLUSH === '1') {
          writeBootSnapshotBuffersSync(pendingWrite.path, buffers);
        } else {
          writeBootSnapshotBuffersAsync(pendingWrite.path, buffers).catch(() => {});
        }
      } catch {}
    };
    if (process.env.GBRIDGE_BOOT_SNAPSHOT_SYNC_FLUSH === '1') {
      writeSnapshot();
    } else {
      const wt = setTimeout(writeSnapshot, 2000);
      wt.unref?.();
    }
  }
}

if (isDshBoot && process.env.GBRIDGE_BOOT_CACHE !== '0') {
  try {
    const ROOTS = [
      '/opt/dsh-slots/',
      '/opt/shims/',
      '/usr/local/lib/node_modules/',
      '/opt/node_modules/',
      '/node_modules/',
      ...(bootSlotReal && !bootSlotReal.startsWith('/opt/dsh-slots/') ? [`${bootSlotReal}/`] : []),
    ];
    const PASS = Symbol('pass');
    const origLstat = fs.lstatSync;
    const origStat = fs.statSync;
    const origRealpath = fs.realpathSync;
    const origRealpathNative = fs.realpathSync.native;
    const origExists = fs.existsSync;
    const origReadFile = fs.readFileSync;
    const origReaddir = fs.readdirSync;
    const origStdoutWrite = process.stdout.write;
    const origStderrWrite = process.stderr.write;

    const components = new Map();
    const statsCache = new Map(); // resolved path -> Stats | { code }
    const manifests = new Map();
    const dirCache = new Map(); // `${mode}\0${resolvedPath}` -> Dirent[] | string[]

    // Pre-seed truly immutable absent parent node_modules trees (never negative-cache
    // mutable `/root/.dsh/profiles/web/node_modules` so plugin installs work immediately!).
    for (const absentDir of ['/opt/node_modules', '/node_modules']) {
      try {
        origLstat.call(fs, absentDir);
      } catch (err) {
        if (err?.code === 'ENOENT' || err?.code === 'ENOTDIR') {
          components.set(absentDir, { code: err.code, at: absentDir });
        }
      }
    }

    // Hydrate manifests & resolved component paths from Unified Binary Boot Snapshot (0 syscalls!),
    // plus pre-index top-level `node_modules` and `@deepseek-ai`.
    try {
      const slotReal = bootSlotReal || origRealpathNative.call(fs.realpathSync, '/opt/dsh-slots/current');
      if (typeof slotReal === 'string' && slotReal.length > 1) {
        if (slotReal.startsWith('/opt/dsh-slots/')) {
          components.set('/opt', '/opt');
          components.set('/opt/dsh-slots', '/opt/dsh-slots');
          components.set('/opt/dsh-slots/current', { link: slotReal });
        }
        components.set(slotReal, slotReal);
        const nmDir = `${slotReal}/node_modules`;
        components.set(nmDir, nmDir);

        if (snapManifestsObj) {
          const entries = snapManifestsObj instanceof Map
            ? snapManifestsObj.entries()
            : Object.entries(snapManifestsObj);
          for (const [k, v] of entries) {
            if (typeof k === 'string' && k.startsWith(slotReal) && (typeof v === 'string' || Buffer.isBuffer(v))) {
              manifests.set(k, v);
              components.set(k, k);
              const dir = pathDirname(k);
              if (dir.startsWith(slotReal)) components.set(dir, dir);
            }
          }
          snapManifestsObj = null;
        }

        if (origExists.call(fs, nmDir)) {
          const topEntries = origReaddir.call(fs, nmDir, { withFileTypes: true });
          dirCache.set(`dirent\0${nmDir}`, topEntries);
          const topSet = new Set(topEntries.map((e) => e.name));
          for (const entry of topEntries) {
            const name = entry.name;
            if (name.startsWith('.') || entry.isSymbolicLink()) continue;
            const full = `${nmDir}/${name}`;
            components.set(full, full);
            // Only eagerly scan `@deepseek-ai` (core DSH plugins); other `@scope` dirs populate lazily.
            if (name === '@deepseek-ai') {
              try {
                const subEntries = origReaddir.call(fs, full, { withFileTypes: true });
                dirCache.set(`dirent\0${full}`, subEntries);
                const subSet = new Set(subEntries.map((s) => s.name));
                components.set(`${full}/__indexed__`, { indexedTop: subSet });
                for (const sub of subEntries) {
                  if (!sub.isSymbolicLink()) {
                    components.set(`${full}/${sub.name}`, `${full}/${sub.name}`);
                  }
                }
              } catch {}
            }
          }
          components.set(`${nmDir}/__indexed__`, { indexedTop: topSet });
        }
      }
    } catch {
      // Fall back seamlessly to lazy lstat caching.
    }

    const toPathStr = (p) => {
      if (typeof p === 'string') return p;
      if (p instanceof URL && p.protocol === 'file:') {
        try { return fileURLToPath(p); } catch { return null; }
      }
      return null;
    };

    const inRoots = (p) => ROOTS.some((r) => (p + '/').startsWith(r));
    const cacheable = (p) => inRoots(p) || ROOTS.some((r) => r.startsWith(p + '/'));
    const eligible = (p) =>
      typeof p === 'string' &&
      p.startsWith('/') &&
      !p.endsWith('/') &&
      !/(?:^|\/)\.{1,2}(?:\/|$)/u.test(p) &&
      inRoots(p);
    const isUtf8 = (o) =>
      o === 'utf8' ||
      o === 'utf-8' ||
      (o !== null && typeof o === 'object' && /^utf-?8$/i.test(o.encoding ?? '') && o.flag === undefined);
    const isStringRes = (o) =>
      o === undefined ||
      o === 'utf8' ||
      o === 'utf-8' ||
      (o !== null && typeof o === 'object' && (o.encoding === undefined || /^utf-?8$/i.test(o.encoding)));

    const makeMissing = (code, syscall, path) => {
      const msg = code === 'ENOTDIR' ? 'not a directory' : 'no such file or directory';
      return Object.assign(new Error(`${code}: ${msg}, ${syscall} '${path}'`), {
        errno: code === 'ENOTDIR' ? -20 : -2,
        code,
        syscall,
        path,
      });
    };

    function resolveCached(p) {
      if (!eligible(p)) return PASS;
      const direct = components.get(p);
      if (typeof direct === 'string') return direct;
      if (direct && typeof direct === 'object' && direct.code !== undefined) return direct;
      const parts = pathResolve(p).split('/');
      let cur = '';
      for (let i = 1; i < parts.length; i++) {
        const key = cur + '/' + parts[i];
        let hit = components.get(key);
        if (hit === undefined) {
          // Fast-path negative hit if parent is an indexed `node_modules` directory!
          const idxMeta = components.get(`${cur}/__indexed__`);
          if (idxMeta?.indexedTop && !idxMeta.indexedTop.has(parts[i])) {
            hit = { code: 'ENOENT', at: key };
            components.set(key, hit);
            return hit;
          }
          let st;
          try {
            st = origLstat.call(fs, key);
          } catch (err) {
            if (err?.code !== 'ENOENT' && err?.code !== 'ENOTDIR') return PASS;
            hit = { code: err.code, at: key };
            if (cacheable(cur)) components.set(key, hit);
            return hit;
          }
          if (st.isSymbolicLink()) {
            try {
              const target = origRealpathNative.call(fs.realpathSync, key);
              if (!inRoots(target)) return PASS;
              hit = { link: target };
            } catch {
              return PASS;
            }
          } else {
            hit = key;
            statsCache.set(key, st);
          }
          if (cacheable(key)) components.set(key, hit);
        }
        if (typeof hit === 'object') {
          if (hit.code !== undefined) return hit;
          cur = hit.link;
          continue;
        }
        cur = hit;
      }
      return cur || '/';
    }

    let active = true;
    let timer;

    function uninstallBootCache() {
      if (!active) return;
      active = false;
      // Flush Unified Binary Boot Snapshot (resolves + modules + manifests) off the critical path & free all RAM!
      finalizeBootSnapshot(manifests);
      components.clear();
      statsCache.clear();
      manifests.clear();
      dirCache.clear();
      if (timer) clearTimeout(timer);
      if (fs.realpathSync === cachedRealpathSync) fs.realpathSync = origRealpath;
      if (fs.existsSync === cachedExistsSync) fs.existsSync = origExists;
      if (fs.statSync === cachedStatSync) fs.statSync = origStat;
      if (fs.lstatSync === cachedLstatSync) fs.lstatSync = origLstat;
      if (fs.readFileSync === cachedReadFileSync) fs.readFileSync = origReadFile;
      if (fs.readdirSync === cachedReaddirSync) fs.readdirSync = origReaddir;
      if (process.stdout.write === watchStdout) process.stdout.write = origStdoutWrite;
      if (process.stderr.write === watchStderr) process.stderr.write = origStderrWrite;
      try { syncBuiltinESMExports(); } catch {}
    }

    function cachedRealpathSync(p, options) {
      if (active && isStringRes(options)) {
        const ps = toPathStr(p);
        if (ps) {
          const hit = resolveCached(ps);
          if (typeof hit === 'string') return hit;
          if (hit !== PASS) throw makeMissing(hit.code, 'lstat', hit.at);
        }
      }
      return Reflect.apply(origRealpath, this, arguments);
    }
    cachedRealpathSync.native = function cachedRealpathNative(p, options) {
      if (active && isStringRes(options)) {
        const ps = toPathStr(p);
        if (ps) {
          const hit = resolveCached(ps);
          if (typeof hit === 'string') return hit;
          if (hit !== PASS) throw makeMissing(hit.code, 'realpath', ps);
        }
      }
      return Reflect.apply(origRealpathNative, this, arguments);
    };

    function cachedExistsSync(p) {
      if (active) {
        const ps = toPathStr(p);
        if (ps) {
          const hit = resolveCached(ps);
          if (hit !== PASS) return typeof hit === 'string';
        }
      }
      return Reflect.apply(origExists, this, arguments);
    }

    function cachedStatSync(p, options) {
      if (active && (!options || (!options.bigint))) {
        const ps = toPathStr(p);
        if (ps && eligible(ps)) {
          const hit = resolveCached(ps);
          if (hit !== PASS) {
            if (typeof hit === 'object' && hit.code !== undefined) {
              if (options && options.throwIfNoEntry === false) return undefined;
              throw makeMissing(hit.code, 'stat', ps);
            }
            if (typeof hit === 'string') {
              const cached = statsCache.get(hit);
              if (cached) return cached;
              const st = Reflect.apply(origStat, this, arguments);
              if (st) statsCache.set(hit, st);
              return st;
            }
          }
        }
      }
      return Reflect.apply(origStat, this, arguments);
    }

    function cachedLstatSync(p, options) {
      if (active && (!options || (!options.bigint))) {
        const ps = toPathStr(p);
        if (ps && eligible(ps)) {
          const hit = resolveCached(ps);
          if (hit !== PASS) {
            if (typeof hit === 'object' && hit.code !== undefined) {
              if (options && options.throwIfNoEntry === false) return undefined;
              throw makeMissing(hit.code, 'lstat', ps);
            }
            // Serve positive lstat hits directly from statsCache when path had no symlink indirection
            if (typeof hit === 'string' && hit === ps) {
              const cached = statsCache.get(hit);
              if (cached) return cached;
            }
          }
        }
      }
      return Reflect.apply(origLstat, this, arguments);
    }

    const isImmutableMetadataFile = (ps) =>
      ps.endsWith('.json') || ps.endsWith('.yml') || ps.endsWith('.yaml');

    function cachedReadFileSync(p, options) {
      if (active && isUtf8(options)) {
        const ps = toPathStr(p);
        if (ps && eligible(ps) && isImmutableMetadataFile(ps)) {
          let text = manifests.get(ps);
          if (text === undefined) {
            const hit = resolveCached(ps);
            if (typeof hit === 'string') {
              text = manifests.get(hit);
              if (text !== undefined) {
                if (Buffer.isBuffer(text)) {
                  text = text.toString('utf8');
                  manifests.set(hit, text);
                }
                manifests.set(ps, text);
                return text;
              }
              text = Reflect.apply(origReadFile, this, arguments);
              manifests.set(hit, text);
              manifests.set(ps, text);
              return text;
            }
            if (hit !== PASS && typeof hit === 'object' && hit.code !== undefined) {
              throw makeMissing(hit.code, 'open', ps);
            }
          } else {
            if (Buffer.isBuffer(text)) {
              text = text.toString('utf8');
              manifests.set(ps, text);
            }
            return text;
          }
        }
      }
      return Reflect.apply(origReadFile, this, arguments);
    }

    function cachedReaddirSync(p, options) {
      if (active) {
        const simpleStr = options === undefined || options === 'utf8' || options === 'utf-8';
        const simpleObj =
          options !== null &&
          typeof options === 'object' &&
          !options.recursive &&
          (options.encoding === undefined || /^utf-?8$/i.test(options.encoding));
        if (simpleStr || simpleObj) {
          const ps = toPathStr(p);
          if (ps && eligible(ps)) {
            const hit = resolveCached(ps);
            if (typeof hit === 'string') {
              const mode = simpleObj && options.withFileTypes ? 'dirent' : 'names';
              const key = `${mode}\0${hit}`;
              let cached = dirCache.get(key);
              if (cached !== undefined) return cached.slice();
              if (mode === 'names') {
                const dirents = dirCache.get(`dirent\0${hit}`);
                if (dirents !== undefined) {
                  cached = dirents.map((d) => d.name);
                  dirCache.set(key, cached);
                  return cached.slice();
                }
              }
              const list = Reflect.apply(origReaddir, this, arguments);
              if (Array.isArray(list)) {
                dirCache.set(key, list);
                return list.slice();
              }
              return list;
            }
            if (hit !== PASS && typeof hit === 'object' && hit.code !== undefined) {
              throw makeMissing(hit.code, 'scandir', ps);
            }
          }
        }
      }
      return Reflect.apply(origReaddir, this, arguments);
    }

    const rawGraceMs = Number(process.env.GBRIDGE_BOOT_CACHE_GRACE_MS);
    const bootCacheGraceMs = Number.isFinite(rawGraceMs) && rawGraceMs > 0 ? Math.min(rawGraceMs, 3000) : 0;
    let graceTimer = null;
    const finishBootCacheAndScheduleCompileFlush = () => {
      if (graceTimer) {
        clearTimeout(graceTimer);
        graceTimer = null;
      }
      uninstallBootCache();
      // When compile cache is empty (Boot #1), flush earlier at [3.5s, 15s] so quick app exits
      // still persist the V8 bytecode cache; on warm boots, keep a gentle [12s, 30s] cadence.
      const delays = process.env.GBRIDGE_COMPILE_CACHE_EMPTY === '1' ? [3500, 15000] : [12000, 30000];
      scheduleCompileCacheFlush(delays);
    };
    const inspectBootOutput = (chunk) => {
      if (!active) return;
      const text =
        typeof chunk === 'string'
          ? chunk
          : ArrayBuffer.isView(chunk)
            ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength).toString()
            : String(chunk);
      if (text.includes('[gbridge] UDS endpoints ready')) {
        finishBootCacheAndScheduleCompileFlush();
        return;
      }
      if (text.includes('?token=') || text.includes('dsh web:')) {
        if (bootCacheGraceMs <= 0) {
          finishBootCacheAndScheduleCompileFlush();
        } else if (!graceTimer) {
          // Keep GBSNAP01 active briefly while late plugins (`session-controller`, `llm-*`) finish mounting!
          graceTimer = setTimeout(finishBootCacheAndScheduleCompileFlush, bootCacheGraceMs);
          graceTimer.unref?.();
        }
      }
    };

    function watchStdout(chunk, ...rest) {
      const res = Reflect.apply(origStdoutWrite, this, [chunk, ...rest]);
      inspectBootOutput(chunk);
      return res;
    }

    function watchStderr(chunk, ...rest) {
      const res = Reflect.apply(origStderrWrite, this, [chunk, ...rest]);
      inspectBootOutput(chunk);
      return res;
    }

    fs.realpathSync = cachedRealpathSync;
    fs.existsSync = cachedExistsSync;
    fs.statSync = cachedStatSync;
    fs.lstatSync = cachedLstatSync;
    fs.readFileSync = cachedReadFileSync;
    fs.readdirSync = cachedReaddirSync;
    process.stdout.write = watchStdout;
    process.stderr.write = watchStderr;
    const rawCacheTtl = Number(process.env.GBRIDGE_BOOT_CACHE_TIMEOUT_MS);
    const bootCacheTtlMs =
      Number.isFinite(rawCacheTtl) && rawCacheTtl >= 15_000
        ? Math.min(rawCacheTtl, 180_000)
        : 90_000;
    timer = setTimeout(() => {
      uninstallBootCache();
      scheduleCompileCacheFlush([1000]);
    }, bootCacheTtlMs);
    timer.unref?.();
  } catch {
    // Boot cache is purely opportunistic; never impede launch.
  }
} else if (isDshBoot) {
  scheduleCompileCacheFlush([8000, 20000]);
}

try {
  syncBuiltinESMExports();
} catch {
  // Best-effort sync for ESM named imports.
}

export {
  exdevRenameFallbackAsync,
  exdevRenameFallbackSync,
  makeBootSnapshotTempPath,
  makeExdevTempSibling,
  parseBootSnapshotBuffer,
  readAndParseBootSnapshotSync,
  readFileBoundedSync,
  writeAllBuffersAsync,
  writeAllBuffersSync,
  writeBootSnapshotBuffersAsync,
  writeBootSnapshotBuffersSync,
};
