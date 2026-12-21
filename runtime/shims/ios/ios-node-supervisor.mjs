/**
 * GrassBag iOS NodeMobile Supervisor (`ios-node-supervisor.mjs`)
 *
 * `NodeMobile` (`node_start`) can only initialize once per iOS process.
 * This lightweight supervisor runs on that dedicated thread for the lifetime of the App,
 * hosting a local authenticated HTTP control server (`127.0.0.1:<SUPERVISOR_PORT>`) so Swift
 * (`IosRuntimeController`) can start, stop, restart, and upgrade the DSH Worker thread cleanly,
 * as well as run fast native-ARM64 `node` scripts requested from the iSH-ARM64 Alpine terminal!
 */
import './ios-intl-segmenter-shim.mjs';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import v8 from 'node:v8';
import { Worker } from 'node:worker_threads';
import { ensureNoProxyHasLoopback, normalizeProxyUrl } from './transport-resilience.mjs';

const supervisorBootStartMs = Date.now();
let lazyInstallDshIntoSlotPromise = null;
async function defaultInstallDshIntoSlot(opts) {
  if (!lazyInstallDshIntoSlotPromise) {
    lazyInstallDshIntoSlotPromise = import('./ios-dsh-slot-installer.mjs').then((m) => m.installDshIntoSlot);
  }
  const fn = await lazyInstallDshIntoSlotPromise;
  return fn(opts);
}

const shimsDir = path.dirname(fileURLToPath(import.meta.url));
const supervisorPort = Number(process.env.GRASSBAG_IOS_SUPERVISOR_PORT || 0);
const supervisorToken = process.env.GRASSBAG_IOS_SUPERVISOR_TOKEN || '';
const nativeRpcPort = Number(process.env.IOS_NATIVE_RPC_PORT || 0);
const nativeRpcToken = process.env.IOS_NATIVE_RPC_TOKEN || '';

export const DEFAULT_INLINE_TIMEOUT_MS = 120_000;
export const DEFAULT_INLINE_MAX_OUTPUT_BYTES = 8 * 1024 * 1024; // 8 MiB
export const MAX_LOG_LINE_BYTES = 512 * 1024; // 512 KiB
export const DEFAULT_WORKER_MAX_OLD_MB = 384;
export const MIN_WORKER_MAX_OLD_MB = 192;
export const MAX_WORKER_MAX_OLD_MB = 512;
export const DEFAULT_WORKER_MAX_YOUNG_MB = 32;
export const MIN_WORKER_MAX_YOUNG_MB = 16;
export const MAX_WORKER_MAX_YOUNG_MB = 64;
export const DEFAULT_INLINE_MAX_OLD_MB = 128;
export const MIN_INLINE_MAX_OLD_MB = 64;
export const MAX_INLINE_MAX_OLD_MB = 256;
export const DEFAULT_INLINE_MAX_YOUNG_MB = 16;
export const MIN_INLINE_MAX_YOUNG_MB = 8;
export const MAX_INLINE_MAX_YOUNG_MB = 32;

export function resolveInlineWorkerResourceLimits({
  env = process.env,
  resourceLimits = {},
} = {}) {
  const rawOld = resourceLimits?.maxOldGenerationSizeMb ?? env?.GB_IOS_INLINE_WORKER_MAX_OLD_MB;
  const parsedOld = rawOld !== undefined && rawOld !== '' ? Number(rawOld) : NaN;
  const maxOldGenerationSizeMb = Math.max(
    MIN_INLINE_MAX_OLD_MB,
    Math.min(
      MAX_INLINE_MAX_OLD_MB,
      Number.isFinite(parsedOld) && parsedOld > 0 ? Math.floor(parsedOld) : DEFAULT_INLINE_MAX_OLD_MB,
    ),
  );

  const rawYoung = resourceLimits?.maxYoungGenerationSizeMb ?? env?.GB_IOS_INLINE_WORKER_MAX_YOUNG_MB;
  const parsedYoung = rawYoung !== undefined && rawYoung !== '' ? Number(rawYoung) : NaN;
  const maxYoungGenerationSizeMb = Math.max(
    MIN_INLINE_MAX_YOUNG_MB,
    Math.min(
      MAX_INLINE_MAX_YOUNG_MB,
      Number.isFinite(parsedYoung) && parsedYoung > 0 ? Math.floor(parsedYoung) : DEFAULT_INLINE_MAX_YOUNG_MB,
    ),
  );

  return {
    maxOldGenerationSizeMb,
    maxYoungGenerationSizeMb,
  };
}

export function resolveWorkerResourceLimits({
  env = process.env,
  cfg = {},
  totalMemBytes = os.totalmem(),
} = {}) {
  let defaultOldMb = DEFAULT_WORKER_MAX_OLD_MB;
  if (Number.isFinite(totalMemBytes) && totalMemBytes > 0) {
    const gib = totalMemBytes / (1024 * 1024 * 1024);
    if (gib <= 3.1) {
      defaultOldMb = 256;
    } else if (gib <= 4.1) {
      defaultOldMb = 320;
    }
  }

  const rawOld = cfg?.maxOldGenerationSizeMb ?? env?.GB_IOS_WORKER_MAX_OLD_MB;
  const parsedOld = rawOld !== undefined && rawOld !== '' ? Number(rawOld) : NaN;
  const maxOldGenerationSizeMb = Math.max(
    MIN_WORKER_MAX_OLD_MB,
    Math.min(
      MAX_WORKER_MAX_OLD_MB,
      Number.isFinite(parsedOld) && parsedOld > 0 ? Math.floor(parsedOld) : defaultOldMb,
    ),
  );

  const rawYoung = cfg?.maxYoungGenerationSizeMb ?? env?.GB_IOS_WORKER_MAX_YOUNG_MB;
  const parsedYoung = rawYoung !== undefined && rawYoung !== '' ? Number(rawYoung) : NaN;
  const maxYoungGenerationSizeMb = Math.max(
    MIN_WORKER_MAX_YOUNG_MB,
    Math.min(
      MAX_WORKER_MAX_YOUNG_MB,
      Number.isFinite(parsedYoung) && parsedYoung > 0 ? Math.floor(parsedYoung) : DEFAULT_WORKER_MAX_YOUNG_MB,
    ),
  );

  return {
    maxOldGenerationSizeMb,
    maxYoungGenerationSizeMb,
  };
}
export const SENSITIVE_INLINE_ENV_KEYS = Object.freeze([
  'GRASSBAG_IOS_SUPERVISOR_PORT',
  'GRASSBAG_IOS_SUPERVISOR_TOKEN',
  'IOS_NATIVE_RPC_PORT',
  'IOS_NATIVE_RPC_TOKEN',
  'GBRIDGE_TOKEN',
  'GBRIDGE_LAN_TOKEN',
]);

export function sanitizeInlineWorkerEnv(extraEnv = {}, baseEnv = process.env) {
  const merged = { ...(baseEnv || {}), ...(extraEnv || {}) };
  for (const key of SENSITIVE_INLINE_ENV_KEYS) {
    delete merged[key];
  }
  return merged;
}

function createCappedOutputCollector(limitBytes) {
  const chunks = [];
  let totalBytes = 0;
  let truncated = false;
  return {
    push(chunk) {
      if (truncated) return;
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), 'utf8');
      if (buf.length === 0) return;
      const remaining = limitBytes - totalBytes;
      if (remaining <= 0) {
        truncated = true;
        return;
      }
      if (buf.length > remaining) {
        chunks.push(buf.subarray(0, remaining));
        totalBytes += remaining;
        truncated = true;
      } else {
        chunks.push(buf);
        totalBytes += buf.length;
      }
    },
    toString() {
      const body = Buffer.concat(chunks).toString('utf8');
      if (!truncated) return body;
      const sep = body.length > 0 && !body.endsWith('\n') ? '\n' : '';
      return `${body}${sep}[output truncated: exceeded ${limitBytes} bytes]\n`;
    },
    get truncated() {
      return truncated;
    },
  };
}

let activeWorker = null;
let workerGen = 0;
let workerMeta = null;
let activeStopPromise = null;

export function notifySwiftEvent(
  eventType,
  payload = {},
  { port = nativeRpcPort, token = nativeRpcToken, timeoutMs = 4_000 } = {},
) {
  if (!port || !token) return null;
  const body = Buffer.from(JSON.stringify({ type: eventType, data: payload }), 'utf8');
  const req = http.request(
    {
      host: '127.0.0.1',
      port,
      path: '/v1/host/event',
      method: 'POST',
      timeout: timeoutMs,
      headers: {
        'content-type': 'application/json',
        'content-length': body.length,
        authorization: `Bearer ${token}`,
      },
    },
    (res) => {
      res.resume();
    },
  );
  req.on('timeout', () => {
    req.destroy();
  });
  req.on('error', () => {});
  req.end(body);
  return req;
}

export function attachLineReader(stream, onLine, { prefix = '', maxLineBytes = MAX_LOG_LINE_BYTES } = {}) {
  if (!stream) return;
  let buf = '';
  let droppingUntilNewline = false;
  const emit = (line) => {
    onLine(prefix ? `${prefix}${line}` : line);
  };
  const truncateLine = (str) => {
    if (Buffer.byteLength(str, 'utf8') <= maxLineBytes) return str;
    return `${Buffer.from(str, 'utf8').subarray(0, maxLineBytes).toString('utf8')} [line truncated]`;
  };
  stream.setEncoding('utf8');
  stream.on('data', (chunk) => {
    let data = chunk;
    if (droppingUntilNewline) {
      const nlIdx = data.indexOf('\n');
      if (nlIdx < 0) return;
      droppingUntilNewline = false;
      data = data.slice(nlIdx + 1);
    }
    if (!data) return;
    buf += data;
    let idx;
    while ((idx = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, idx);
      buf = buf.slice(idx + 1);
      emit(truncateLine(line));
    }
    if (Buffer.byteLength(buf, 'utf8') > maxLineBytes) {
      emit(truncateLine(buf));
      buf = '';
      droppingUntilNewline = true;
    }
  });
  stream.on('end', () => {
    if (!droppingUntilNewline && buf.trim()) {
      emit(truncateLine(buf));
    }
    buf = '';
    droppingUntilNewline = false;
  });
}

export function isAuthorizedBearer(authHeader, expectedToken = supervisorToken) {
  if (typeof expectedToken !== 'string' || expectedToken.length === 0) return false;
  if (typeof authHeader !== 'string' || !authHeader.startsWith('Bearer ')) return false;
  const provided = authHeader.slice('Bearer '.length);
  if (provided.length === 0) return false;
  const providedBuf = Buffer.from(provided, 'utf8');
  const expectedBuf = Buffer.from(expectedToken, 'utf8');
  if (providedBuf.length !== expectedBuf.length) return false;
  return crypto.timingSafeEqual(providedBuf, expectedBuf);
}

function emitLogLine(line) {
  const clean = String(line || '').replace(/\r?\n$/, '');
  if (!clean) return;
  notifySwiftEvent('engine_log', { line: clean });
}

function validateWorkerConfig(cfg) {
  if (!cfg || typeof cfg !== 'object' || Array.isArray(cfg)) {
    const err = new Error('Invalid worker config: expected JSON object');
    err.statusCode = 400;
    throw err;
  }
  const missing = [];
  for (const field of ['homeDir', 'dshHome', 'engineDir']) {
    if (typeof cfg[field] !== 'string' || cfg[field].trim().length === 0) {
      missing.push(field);
    }
  }
  if (missing.length > 0) {
    const err = new Error(`Missing required worker config field(s): ${missing.join(', ')}`);
    err.statusCode = 400;
    throw err;
  }
}

function terminateWorkerGracefully(w, killTimeoutMs = 1_800) {
  const effectiveKillTimeoutMs =
    Number.isFinite(Number(killTimeoutMs)) && Number(killTimeoutMs) > 0
      ? Math.floor(Number(killTimeoutMs))
      : 1_800;
  return new Promise((resolve) => {
    let done = false;
    let killTimer = null;
    const finish = () => {
      if (done) return;
      done = true;
      if (killTimer) {
        clearTimeout(killTimer);
        killTimer = null;
      }
      resolve();
    };
    w.once('exit', finish);
    try {
      w.postMessage({ type: 'shutdown' });
    } catch {}
    if (!done) {
      killTimer = setTimeout(() => {
        killTimer = null;
        if (done) return;
        Promise.resolve(w.terminate()).then(finish, finish);
      }, effectiveKillTimeoutMs);
      killTimer.unref?.();
    }
  });
}

export async function stopActiveWorker({ incrementGen = true, killTimeoutMs = 1_800 } = {}) {
  if (incrementGen) {
    workerGen += 1;
  }
  const w = activeWorker;
  activeWorker = null;
  workerMeta = null;
  const prevStop = activeStopPromise;
  if (!w && !prevStop) return;

  let thisStop;
  const combined = (async () => {
    if (prevStop) {
      try {
        await prevStop;
      } catch {}
    }
    if (w) {
      await terminateWorkerGracefully(w, killTimeoutMs);
    }
  })();
  thisStop = combined.finally(() => {
    if (activeStopPromise === thisStop) {
      activeStopPromise = null;
    }
  });
  activeStopPromise = thisStop;
  await thisStop;
}

export async function startEngineWorker(cfg, { WorkerCtor = Worker, killTimeoutMs = 1_800 } = {}) {
  validateWorkerConfig(cfg);
  const gen = ++workerGen;
  await stopActiveWorker({ incrementGen: false, killTimeoutMs });
  if (workerGen !== gen) {
    return { ok: false, superseded: true, error: 'worker_start_superseded', generation: gen };
  }

  const shimUrl = pathToFileURL(path.join(shimsDir, 'ios-shim.mjs')).href;
  const workerEntry = path.join(shimsDir, 'ios-engine-worker.mjs');
  const compileCacheDir = path.join(cfg.homeDir, '.cache', 'v8-compile-cache');
  await fs.promises.mkdir(compileCacheDir, { recursive: true });

  const hasThermalLevel =
    cfg &&
    cfg.thermalReliefLevel !== undefined &&
    cfg.thermalReliefLevel !== null &&
    cfg.thermalReliefLevel !== '' &&
    Number.isFinite(Number(cfg.thermalReliefLevel));
  const initialThermalLevel = hasThermalLevel
    ? Math.max(0, Math.min(3, Math.floor(Number(cfg.thermalReliefLevel))))
    : null;
  const initialThermalThrottle =
    initialThermalLevel !== null
      ? initialThermalLevel >= 2
        ? '1'
        : '0'
      : process.env.GB_IOS_THERMAL_THROTTLE === '1'
        ? '1'
        : '0';

  const normalizedProxyUrl = normalizeProxyUrl(cfg.proxyUrl || '');
  const effectiveNoProxy = ensureNoProxyHasLoopback(cfg.noProxy || '');

  const workerEnv = {
    ...process.env,
    HOME: cfg.homeDir,
    DSH_HOME: cfg.dshHome,
    TMPDIR: cfg.sharedTmpDir || process.env.TMPDIR,
    DSH_IOS_DOCUMENTS: cfg.documentsDir || cfg.workspaceDir,
    GRASSBAG_IOS_HOST_HOME: cfg.homeDir,
    GRASSBAG_IOS_SHARED_TMP: cfg.sharedTmpDir || process.env.TMPDIR,
    GRASSBAG_IOS_ENGINE_DIR: cfg.engineDir,
    NODE_COMPILE_CACHE: compileCacheDir,
    GB_IOS_THERMAL_THROTTLE: initialThermalThrottle,
    GBRIDGE_TOKEN: cfg.bridgeToken,
    GBRIDGE_LAN_ENABLED: '1',
    GBRIDGE_LAN_HOST: '127.0.0.1',
    GBRIDGE_LAN_PORT: String(cfg.bridgePort || 13180),
    GBRIDGE_LAN_TOKEN: cfg.bridgeToken,
    GBRIDGE_MDNS: '0',
    GBRIDGE_UDS_PATH: cfg.bridgeSocketPath || '',
    GBRIDGE_LOCAL_IOS: '1',
    GBRIDGE_LOCAL_ANDROID: '1',
    IOS_NATIVE_RPC_PORT: String(nativeRpcPort),
    IOS_NATIVE_RPC_TOKEN: nativeRpcToken,
    NODE_USE_ENV_PROXY: '1',
  };
  if (normalizedProxyUrl) {
    workerEnv.HTTP_PROXY = normalizedProxyUrl;
    workerEnv.HTTPS_PROXY = normalizedProxyUrl;
    workerEnv.http_proxy = normalizedProxyUrl;
    workerEnv.https_proxy = normalizedProxyUrl;
    workerEnv.NO_PROXY = effectiveNoProxy;
    workerEnv.no_proxy = effectiveNoProxy;
  } else {
    delete workerEnv.HTTP_PROXY;
    delete workerEnv.HTTPS_PROXY;
    delete workerEnv.http_proxy;
    delete workerEnv.https_proxy;
    delete workerEnv.ALL_PROXY;
    delete workerEnv.all_proxy;
    delete workerEnv.NO_PROXY;
    delete workerEnv.no_proxy;
  }
  delete workerEnv.GRASSBAG_IOS_SUPERVISOR_PORT;
  delete workerEnv.GRASSBAG_IOS_SUPERVISOR_TOKEN;

  const resourceLimits = resolveWorkerResourceLimits({ env: process.env, cfg });

  // `--expose-gc` is a process-wide V8 flag in Node.js; passing it inside Worker `execArgv`
  // throws `ERR_WORKER_INVALID_EXEC_ARGV`. `GbNodeMobileBridge.m` already passes `--expose-gc`
  // to the host process (which Workers inherit automatically). Enable it via `v8.setFlagsFromString`
  // only when the parent isolate doesn't already expose `globalThis.gc`.
  if (typeof globalThis.gc !== 'function') {
    try {
      v8.setFlagsFromString('--expose_gc');
    } catch {}
  }

  if (workerGen !== gen) {
    return { ok: false, superseded: true, error: 'worker_start_superseded', generation: gen };
  }

  const w = new WorkerCtor(workerEntry, {
    workerData: cfg,
    env: workerEnv,
    execArgv: ['--expose-internals', `--import=${shimUrl}`],
    resourceLimits,
    stdout: true,
    stderr: true,
    trackUnmanagedFds: false,
  });

  if (workerGen !== gen) {
    try {
      await w.terminate();
    } catch {}
    return { ok: false, superseded: true, error: 'worker_start_superseded', generation: gen };
  }

  activeWorker = w;
  workerMeta = {
    gen,
    startedAt: Date.now(),
    port: cfg.bridgePort || 13180,
    dshWebUrl: '',
    thermalLevel: initialThermalLevel ?? 0,
    resourceLimits,
  };

  const inspectOutputLine = (line) => {
    emitLogLine(line);
    const webMatch = line.match(/dsh web:\s*(https?:\/\/127\.0\.0\.1:(\d+)[^\s]*)/i);
    if (webMatch && activeWorker === w && workerGen === gen) {
      const url = webMatch[1];
      const detectedWebPort = Number(webMatch[2]) || 0;
      workerMeta.dshWebUrl = url;
      notifySwiftEvent('engine_web_url', {
        dshWebUrl: url,
        webPort: detectedWebPort,
      });
    }
  };

  attachLineReader(w.stdout, inspectOutputLine);
  attachLineReader(w.stderr, inspectOutputLine, { prefix: '[stderr] ' });

  w.on('message', (msg) => {
    if (activeWorker !== w || workerGen !== gen) return;
    if (msg && msg.type === 'booting' && msg.port) {
      workerMeta.port = Number(msg.port);
      notifySwiftEvent('worker_booting', { port: workerMeta.port, generation: gen });
    }
  });

  w.on('error', (err) => {
    emitLogLine(`[grassbag-ios] Engine worker error: ${err?.stack || err?.message || err}`);
  });

  w.on('exit', (code) => {
    if (activeWorker === w) {
      activeWorker = null;
      workerMeta = null;
      notifySwiftEvent('worker_exited', { exitCode: code, generation: gen });
    }
  });

  return { ok: true, generation: gen, port: workerMeta.port };
}

export function runInlineNodeScript({
  argv,
  cwd,
  env,
  stdinText = '',
  timeoutMs = DEFAULT_INLINE_TIMEOUT_MS,
  maxOutputBytes = DEFAULT_INLINE_MAX_OUTPUT_BYTES,
  resourceLimits,
} = {}) {
  const effectiveTimeoutMs =
    Number.isFinite(Number(timeoutMs)) && Number(timeoutMs) > 0
      ? Math.floor(Number(timeoutMs))
      : DEFAULT_INLINE_TIMEOUT_MS;
  const effectiveMaxOutputBytes =
    Number.isFinite(Number(maxOutputBytes)) && Number(maxOutputBytes) > 0
      ? Math.floor(Number(maxOutputBytes))
      : DEFAULT_INLINE_MAX_OUTPUT_BYTES;

  return new Promise((resolve) => {
    const shimUrl = pathToFileURL(path.join(shimsDir, 'ios-shim.mjs')).href;
    const runnerCode = `
      import { workerData } from 'node:worker_threads';
      import Module from 'node:module';
      import path from 'node:path';
      import { pathToFileURL } from 'node:url';
      const { argv, cwd } = workerData;
      const baseDir = cwd ? path.resolve(cwd) : process.cwd();
      if (argv[0] === '-v' || argv[0] === '--version') {
        process.stdout.write(process.version + '\\n');
        process.exit(0);
      }
      if (argv[0] === '-e' || argv[0] === '--eval') {
        const evalFile = path.join(baseDir, 'eval.cjs');
        const fn = new Function('require', '__filename', '__dirname', argv[1] || '');
        const req = Module.createRequire(evalFile);
        await Promise.resolve(fn(req, evalFile, baseDir));
      } else if (argv[0] === '-p' || argv[0] === '--print') {
        const evalFile = path.join(baseDir, 'eval.cjs');
        const fn = new Function('require', '__filename', '__dirname', 'return (' + (argv[1] || 'undefined') + ')');
        const req = Module.createRequire(evalFile);
        const val = await Promise.resolve(fn(req, evalFile, baseDir));
        process.stdout.write(String(val) + '\\n');
      } else if (argv.length > 0) {
        const entry = path.resolve(baseDir, argv[0]);
        process.argv = [process.execPath, entry, ...argv.slice(1)];
        await import(pathToFileURL(entry).href);
      } else {
        process.stdout.write(process.version + '\\n');
      }
    `;
    const workerEnv = sanitizeInlineWorkerEnv(env);
    const effectiveResourceLimits = resolveInlineWorkerResourceLimits({
      env: workerEnv,
      resourceLimits,
    });
    const w = new Worker(runnerCode, {
      eval: true,
      workerData: { argv: Array.isArray(argv) ? argv : [], cwd },
      env: workerEnv,
      execArgv: ['--expose-internals', `--import=${shimUrl}`],
      resourceLimits: effectiveResourceLimits,
      stdin: true,
      stdout: true,
      stderr: true,
      trackUnmanagedFds: false,
    });
    const outCollector = createCappedOutputCollector(effectiveMaxOutputBytes);
    const errCollector = createCappedOutputCollector(effectiveMaxOutputBytes);
    let settled = false;
    let timedOut = false;

    const finish = (code) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      const stderrText = errCollector.toString();
      const timeoutNotice = timedOut
        ? `${stderrText && !stderrText.endsWith('\n') ? '\n' : ''}[grassbag-ios] Inline node script timed out after ${effectiveTimeoutMs}ms and was terminated.\n`
        : '';
      resolve({
        ok: !timedOut,
        timedOut,
        stdoutTruncated: outCollector.truncated,
        stderrTruncated: errCollector.truncated,
        exitCode: timedOut ? 124 : (code ?? 0),
        stdout: outCollector.toString(),
        stderr: `${stderrText}${timeoutNotice}`,
      });
    };

    const timer = setTimeout(() => {
      if (settled) return;
      timedOut = true;
      w.terminate().then(
        () => finish(124),
        () => finish(124),
      );
    }, effectiveTimeoutMs);
    timer.unref?.();

    w.stdout?.on('data', (c) => outCollector.push(c));
    w.stderr?.on('data', (c) => errCollector.push(c));
    if (stdinText) {
      w.stdin?.end(stdinText);
    } else {
      w.stdin?.end();
    }
    w.on('error', (e) => errCollector.push(`${e.stack || e.message}\n`));
    w.on('exit', (code) => finish(code));
  });
}

export function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    let settled = false;
    const fail = (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    };
    req.on('data', (c) => {
      if (settled) return;
      const buf = Buffer.isBuffer(c) ? c : Buffer.from(String(c), 'utf8');
      size += buf.length;
      if (size > 2 * 1024 * 1024) {
        const err = new Error('Request body too large');
        err.statusCode = 413;
        fail(err);
        req.destroy?.(err);
        return;
      }
      chunks.push(buf);
    });
    req.on('end', () => {
      if (settled) return;
      settled = true;
      try {
        const raw = Buffer.concat(chunks).toString('utf8');
        resolve(raw ? JSON.parse(raw) : {});
      } catch (e) {
        const err = new Error(`Invalid JSON body: ${e?.message || String(e)}`);
        err.statusCode = 400;
        err.cause = e;
        reject(err);
      }
    });
    req.on('aborted', () => {
      const err = new Error('Request aborted');
      err.statusCode = 499;
      err.code = 'ECONNRESET';
      err.aborted = true;
      fail(err);
    });
    req.on('close', () => {
      if (!settled && !req.complete) {
        const err = new Error('Request closed prematurely');
        err.statusCode = 499;
        err.code = 'ECONNRESET';
        err.aborted = true;
        fail(err);
      }
    });
    req.on('error', fail);
  });
}

function requestWorkerGc(worker, reason, timeoutMs = 1_500) {
  if (!worker || typeof worker.postMessage !== 'function') {
    return Promise.resolve({
      workerNotified: false,
      workerGcInvoked: false,
      workerGcAcked: false,
      workerMemoryUsage: null,
    });
  }
  const canListen =
    typeof worker.on === 'function' &&
    (typeof worker.off === 'function' || typeof worker.removeListener === 'function');
  if (!canListen) {
    try {
      worker.postMessage({ type: 'gc', reason });
      return Promise.resolve({
        workerNotified: true,
        workerGcInvoked: false,
        workerGcAcked: false,
        workerMemoryUsage: null,
      });
    } catch {
      return Promise.resolve({
        workerNotified: false,
        workerGcInvoked: false,
        workerGcAcked: false,
        workerMemoryUsage: null,
      });
    }
  }

  const requestId = crypto.randomUUID();
  const detach = (event, fn) => {
    if (typeof worker.off === 'function') worker.off(event, fn);
    else worker.removeListener(event, fn);
  };

  return new Promise((resolve) => {
    let settled = false;
    let timer = null;
    const finish = (result) => {
      if (settled) return;
      settled = true;
      if (timer) {
        clearTimeout(timer);
        timer = null;
      }
      detach('message', onMessage);
      detach('exit', onExit);
      resolve(result);
    };
    const onMessage = (msg) => {
      if (!msg || msg.type !== 'gc_result') return;
      if (msg.requestId !== requestId && msg.requestId !== null && msg.requestId !== undefined) {
        return;
      }
      finish({
        workerNotified: true,
        workerGcInvoked: Boolean(msg.invoked),
        workerGcAcked: true,
        workerMemoryUsage: msg.memoryUsage ?? null,
        ...(msg.error ? { workerGcError: String(msg.error) } : {}),
      });
    };
    const onExit = () => {
      finish({
        workerNotified: true,
        workerGcInvoked: false,
        workerGcAcked: false,
        workerMemoryUsage: null,
      });
    };

    worker.on('message', onMessage);
    worker.on('exit', onExit);
    timer = setTimeout(() => {
      finish({
        workerNotified: true,
        workerGcInvoked: false,
        workerGcAcked: false,
        workerMemoryUsage: null,
      });
    }, Math.max(50, Math.floor(Number(timeoutMs) || 1_500)));
    timer.unref?.();

    try {
      worker.postMessage({ type: 'gc', reason, requestId });
    } catch {
      finish({
        workerNotified: false,
        workerGcInvoked: false,
        workerGcAcked: false,
        workerMemoryUsage: null,
      });
    }
  });
}

export function createSupervisorServer(
  expectedToken = supervisorToken,
  {
    installDsh = defaultInstallDshIntoSlot,
    onEvent = notifySwiftEvent,
    getActiveWorker = () => activeWorker,
    gcTimeoutMs = 1_500,
  } = {},
) {
  let activeInstall = null;

  return http.createServer(async (req, res) => {
    const sendJson = (code, obj) => {
      if (res.writableEnded || res.destroyed || res.headersSent) return;
      const body = Buffer.from(JSON.stringify(obj), 'utf8');
      res.writeHead(code, {
        'content-type': 'application/json',
        'content-length': body.length,
      });
      res.end(body);
    };

    if (!isAuthorizedBearer(req.headers.authorization, expectedToken)) {
      sendJson(401, { ok: false, error: 'unauthorized' });
      return;
    }

    try {
      if (req.method === 'GET' && req.url === '/v1/health') {
        sendJson(200, {
          ok: true,
          nodeVersion: process.version,
          workerRunning: getActiveWorker() !== null,
          generation: workerGen,
          port: workerMeta?.port ?? 0,
          dshWebUrl: workerMeta?.dshWebUrl ?? '',
          resourceLimits: workerMeta?.resourceLimits ?? resolveWorkerResourceLimits(),
          installInProgress: activeInstall !== null,
        });
        return;
      }

      if (req.method === 'POST' && req.url === '/v1/worker/start') {
        const cfg = await readJsonBody(req);
        const result = await startEngineWorker(cfg);
        sendJson(result?.superseded ? 409 : 200, result);
        return;
      }

      if (req.method === 'POST' && req.url === '/v1/worker/stop') {
        await stopActiveWorker();
        sendJson(200, { ok: true });
        return;
      }

      if (req.method === 'POST' && req.url === '/v1/worker/exec-node') {
        const body = await readJsonBody(req);
        const outcome = await runInlineNodeScript(body);
        sendJson(200, outcome);
        return;
      }

      if (req.method === 'POST' && req.url === '/v1/worker/install-dsh') {
        if (activeInstall !== null) {
          sendJson(409, {
            ok: false,
            error: 'install_in_progress',
            message: '已有正在进行的 DSH 核心安装任务',
          });
          return;
        }
        const body = await readJsonBody(req);
        const version = typeof body?.version === 'string' ? body.version.trim() : '';
        const stageDir = typeof body?.stageDir === 'string' ? body.stageDir.trim() : '';
        const registries = Array.isArray(body?.registries) ? body.registries : undefined;
        if (!version || !stageDir) {
          sendJson(400, { ok: false, error: '缺少必填参数 version 或 stageDir' });
          return;
        }
        if (activeInstall !== null) {
          sendJson(409, {
            ok: false,
            error: 'install_in_progress',
            message: '已有正在进行的 DSH 核心安装任务',
          });
          return;
        }
        if (req.aborted || res.destroyed || res.writableEnded) {
          return;
        }

        const controller = new AbortController();
        const installToken = { controller, version, stageDir, startedAt: Date.now() };
        activeInstall = installToken;
        const onResClose = () => {
          if (!res.writableEnded && !controller.signal.aborted) {
            controller.abort(new Error('client_disconnected'));
          }
        };
        res.on('close', onResClose);

        let lastProgressAt = 0;
        let lastPhase = '';
        try {
          const result = await installDsh({
            version,
            stageDir,
            registries,
            signal: controller.signal,
            onProgress: (progress) => {
              const now = Date.now();
              const phase = String(progress?.phase || '');
              const pct = Number(progress?.percent ?? 0);
              if (phase === lastPhase && pct < 100 && now - lastProgressAt < 120) {
                return;
              }
              lastProgressAt = now;
              lastPhase = phase;
              try {
                onEvent('upgrade_progress', {
                  version,
                  phase,
                  percent: pct,
                  message: String(progress?.message || ''),
                  completedPackages: progress?.completedPackages,
                  totalPackages: progress?.totalPackages,
                });
              } catch {}
            },
          });
          sendJson(200, result);
        } catch (err) {
          if (controller.signal.aborted || err?.name === 'AbortError') {
            sendJson(200, { ok: false, cancelled: true, error: '安装已取消' });
          } else {
            const statusCode = Number.isInteger(err?.statusCode) ? err.statusCode : 500;
            sendJson(statusCode, { ok: false, error: err?.message || String(err) });
          }
        } finally {
          res.removeListener('close', onResClose);
          if (activeInstall === installToken) {
            activeInstall = null;
          }
        }
        return;
      }

      if (req.method === 'POST' && req.url === '/v1/worker/install-dsh/cancel') {
        if (activeInstall && !activeInstall.controller.signal.aborted) {
          activeInstall.controller.abort(new Error('cancelled'));
          sendJson(200, { ok: true, cancelled: true });
        } else {
          sendJson(200, { ok: true, cancelled: false });
        }
        return;
      }

      if (req.method === 'POST' && req.url === '/v1/worker/gc') {
        const body = await readJsonBody(req);
        const reason = typeof body?.reason === 'string' && body.reason ? body.reason : 'memory_pressure';
        let supervisorGcInvoked = false;
        if (typeof globalThis.gc === 'function') {
          try {
            globalThis.gc();
            supervisorGcInvoked = true;
          } catch {}
        }
        const worker = getActiveWorker();
        const workerGc = await requestWorkerGc(worker, reason, gcTimeoutMs);
        sendJson(200, {
          ok: true,
          reason,
          supervisorGcInvoked,
          workerNotified: workerGc.workerNotified,
          workerGcInvoked: workerGc.workerGcInvoked,
          workerGcAcked: workerGc.workerGcAcked,
          workerMemoryUsage: workerGc.workerMemoryUsage,
          ...(workerGc.workerGcError ? { workerGcError: workerGc.workerGcError } : {}),
          memoryUsage: process.memoryUsage(),
        });
        return;
      }

      if (req.method === 'POST' && req.url === '/v1/worker/thermal') {
        const body = await readJsonBody(req);
        const rawInput = body?.level;
        const rawLevel =
          rawInput === undefined || rawInput === null || rawInput === '' || typeof rawInput === 'boolean'
            ? NaN
            : Number(rawInput);
        if (!Number.isFinite(rawLevel)) {
          sendJson(400, { ok: false, error: 'invalid_thermal_level' });
          return;
        }
        const level = Math.max(0, Math.min(3, Math.floor(rawLevel)));
        if (workerMeta && getActiveWorker() === activeWorker) {
          workerMeta.thermalLevel = level;
        }
        let workerNotified = false;
        const worker = getActiveWorker();
        if (worker && typeof worker.postMessage === 'function') {
          try {
            worker.postMessage({ type: 'thermal', level });
            workerNotified = true;
          } catch {}
        }
        sendJson(200, {
          ok: true,
          level,
          throttled: level >= 2,
          workerNotified,
        });
        return;
      }

      if (req.method === 'POST' && req.url === '/v1/worker/network-changed') {
        const body = await readJsonBody(req);
        const reason = typeof body?.reason === 'string' && body.reason.trim() ? body.reason.trim() : 'network_changed';
        const proxyUrl = typeof body?.proxyUrl === 'string' ? normalizeProxyUrl(body.proxyUrl) : undefined;
        const noProxy = typeof body?.noProxy === 'string' ? ensureNoProxyHasLoopback(body.noProxy) : undefined;
        let workerNotified = false;
        const worker = getActiveWorker();
        if (worker && typeof worker.postMessage === 'function') {
          try {
            worker.postMessage({
              type: 'network_changed',
              reason,
              ...(proxyUrl !== undefined ? { proxyUrl } : {}),
              ...(noProxy !== undefined ? { noProxy } : {}),
            });
            workerNotified = true;
          } catch {}
        }
        sendJson(200, {
          ok: true,
          reason,
          workerNotified,
        });
        return;
      }

      sendJson(404, { ok: false, error: 'not_found' });
    } catch (err) {
      if (res.writableEnded || res.destroyed) return;
      const statusCode = Number.isInteger(err?.statusCode) ? err.statusCode : 500;
      sendJson(statusCode, { ok: false, error: err?.message || String(err) });
    }
  });
}

function isExecutedDirectly() {
  if (!process.argv[1]) return false;
  const selfPath = fileURLToPath(import.meta.url);
  try {
    return fs.realpathSync(process.argv[1]) === fs.realpathSync(selfPath);
  } catch {
    return path.resolve(process.argv[1]) === path.resolve(selfPath);
  }
}

if (isExecutedDirectly()) {
  process.on('uncaughtException', (err) => {
    emitLogLine(`[grassbag-ios-supervisor] Uncaught exception (recovered): ${err?.stack || err?.message || err}`);
  });
  process.on('unhandledRejection', (reason) => {
    emitLogLine(`[grassbag-ios-supervisor] Unhandled rejection (recovered): ${reason?.stack || reason?.message || reason}`);
  });

  if (!supervisorPort || !supervisorToken) {
    console.error('[grassbag-ios-supervisor] Missing GRASSBAG_IOS_SUPERVISOR_PORT or token');
    process.exit(2);
  }

  const server = createSupervisorServer();
  server.listen(supervisorPort, '127.0.0.1', () => {
    const listenMs = Math.max(0, Date.now() - supervisorBootStartMs);
    emitLogLine(`[boot-timing] stage=ios_supervisor_listen ms=${listenMs}`);
    notifySwiftEvent('supervisor_ready', {
      supervisorPort,
      nodeVersion: process.version,
      bootMs: listenMs,
    });
  });

  // Keep supervisor event loop alive permanently across worker restarts.
  setInterval(() => {}, 60_000);
}
