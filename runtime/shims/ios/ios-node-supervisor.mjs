/**
 * GrassBag iOS NodeMobile Supervisor (`ios-node-supervisor.mjs`)
 *
 * `NodeMobile` (`node_start`) can only initialize once per iOS process.
 * This lightweight supervisor runs on that dedicated thread for the lifetime of the App,
 * hosting a local authenticated HTTP control server (`127.0.0.1:<SUPERVISOR_PORT>`) so Swift
 * (`IosRuntimeController`) can start, stop, restart, and upgrade the DSH Worker thread cleanly,
 * as well as run fast native-ARM64 `node` scripts requested from the iSH-ARM64 Alpine terminal!
 */
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';

const shimsDir = path.dirname(fileURLToPath(import.meta.url));
const supervisorPort = Number(process.env.GRASSBAG_IOS_SUPERVISOR_PORT || 0);
const supervisorToken = process.env.GRASSBAG_IOS_SUPERVISOR_TOKEN || '';
const nativeRpcPort = Number(process.env.IOS_NATIVE_RPC_PORT || 0);
const nativeRpcToken = process.env.IOS_NATIVE_RPC_TOKEN || '';

export const DEFAULT_INLINE_TIMEOUT_MS = 120_000;
export const DEFAULT_INLINE_MAX_OUTPUT_BYTES = 8 * 1024 * 1024; // 8 MiB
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

function notifySwiftEvent(eventType, payload = {}) {
  if (!nativeRpcPort || !nativeRpcToken) return;
  const body = Buffer.from(JSON.stringify({ type: eventType, data: payload }), 'utf8');
  const req = http.request({
    host: '127.0.0.1',
    port: nativeRpcPort,
    path: '/v1/host/event',
    method: 'POST',
    timeout: 4_000,
    headers: {
      'content-type': 'application/json',
      'content-length': body.length,
      authorization: `Bearer ${nativeRpcToken}`,
    },
  });
  req.on('error', () => {});
  req.end(body);
}

function emitLogLine(line) {
  const clean = String(line || '').replace(/\r?\n$/, '');
  if (!clean) return;
  notifySwiftEvent('engine_log', { line: clean });
}

async function stopActiveWorker() {
  const w = activeWorker;
  activeWorker = null;
  workerMeta = null;
  if (!w) return;
  workerGen += 1;
  await new Promise((resolve) => {
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      resolve();
    };
    w.once('exit', finish);
    try {
      w.postMessage({ type: 'shutdown' });
    } catch {}
    setTimeout(() => {
      w.terminate().then(finish, finish);
    }, 1_800).unref?.();
  });
}

async function startEngineWorker(cfg) {
  await stopActiveWorker();
  const gen = ++workerGen;
  const shimUrl = pathToFileURL(path.join(shimsDir, 'ios-shim.mjs')).href;
  const workerEntry = path.join(shimsDir, 'ios-engine-worker.mjs');
  const compileCacheDir = path.join(cfg.homeDir, '.cache', 'v8-compile-cache');
  fs.mkdirSync(compileCacheDir, { recursive: true });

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
    ...(cfg.proxyUrl
      ? {
          HTTP_PROXY: cfg.proxyUrl,
          HTTPS_PROXY: cfg.proxyUrl,
          ALL_PROXY: cfg.proxyUrl,
          NODE_USE_ENV_PROXY: '1',
        }
      : {}),
  };
  delete workerEnv.GRASSBAG_IOS_SUPERVISOR_PORT;
  delete workerEnv.GRASSBAG_IOS_SUPERVISOR_TOKEN;

  const w = new Worker(workerEntry, {
    workerData: cfg,
    env: workerEnv,
    execArgv: ['--expose-internals', `--import=${shimUrl}`],
    stdout: true,
    stderr: true,
    trackUnmanagedFds: false,
  });

  activeWorker = w;
  workerMeta = { gen, startedAt: Date.now(), port: cfg.bridgePort || 13180, dshWebUrl: '' };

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

  const attachLineReader = (stream, prefix = '') => {
    if (!stream) return;
    let buf = '';
    stream.setEncoding('utf8');
    stream.on('data', (chunk) => {
      buf += chunk;
      let idx;
      while ((idx = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, idx);
        buf = buf.slice(idx + 1);
        inspectOutputLine(prefix ? `${prefix}${line}` : line);
      }
    });
    stream.on('end', () => {
      if (buf.trim()) inspectOutputLine(prefix ? `${prefix}${buf}` : buf);
    });
  };

  attachLineReader(w.stdout);
  attachLineReader(w.stderr, '[stderr] ');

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
    const w = new Worker(runnerCode, {
      eval: true,
      workerData: { argv: Array.isArray(argv) ? argv : [], cwd },
      env: workerEnv,
      execArgv: ['--expose-internals', `--import=${shimUrl}`],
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

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on('data', (c) => {
      size += c.length;
      if (size > 2 * 1024 * 1024) {
        req.destroy(new Error('Request body too large'));
        return;
      }
      chunks.push(c);
    });
    req.on('end', () => {
      try {
        const raw = Buffer.concat(chunks).toString('utf8');
        resolve(raw ? JSON.parse(raw) : {});
      } catch (e) {
        reject(e);
      }
    });
    req.on('error', reject);
  });
}

function createSupervisorServer() {
  return http.createServer(async (req, res) => {
    const auth = req.headers.authorization || '';
    if (auth !== `Bearer ${supervisorToken}`) {
      res.writeHead(401, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: 'unauthorized' }));
      return;
    }

    const sendJson = (code, obj) => {
      const body = Buffer.from(JSON.stringify(obj), 'utf8');
      res.writeHead(code, {
        'content-type': 'application/json',
        'content-length': body.length,
      });
      res.end(body);
    };

    try {
      if (req.method === 'GET' && req.url === '/v1/health') {
        sendJson(200, {
          ok: true,
          nodeVersion: process.version,
          workerRunning: activeWorker !== null,
          generation: workerGen,
          port: workerMeta?.port ?? 0,
          dshWebUrl: workerMeta?.dshWebUrl ?? '',
        });
        return;
      }

      if (req.method === 'POST' && req.url === '/v1/worker/start') {
        const cfg = await readJsonBody(req);
        const result = await startEngineWorker(cfg);
        sendJson(200, result);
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

      sendJson(404, { ok: false, error: 'not_found' });
    } catch (err) {
      sendJson(500, { ok: false, error: err?.message || String(err) });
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
  if (!supervisorPort || !supervisorToken) {
    console.error('[grassbag-ios-supervisor] Missing GRASSBAG_IOS_SUPERVISOR_PORT or token');
    process.exit(2);
  }

  const server = createSupervisorServer();
  server.listen(supervisorPort, '127.0.0.1', () => {
    notifySwiftEvent('supervisor_ready', {
      supervisorPort,
      nodeVersion: process.version,
    });
  });

  // Keep supervisor event loop alive permanently across worker restarts.
  setInterval(() => {}, 60_000);
}
