import test from 'node:test';
import assert from 'node:assert/strict';
import { getEventListeners } from 'node:events';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { registerHooks } from 'node:module';

const EXPECTED_DISABLED_MSG = '当前版本为轻量化模式（已默认关闭 iSH），如需终端命令请连接远程主机';

function installDshStubs() {
  const stubUrl =
    'data:text/javascript,' +
    encodeURIComponent(
      'export class SubprocessExecutableNotFoundError extends Error {}\n' +
        'export class SubprocessRuntime { constructor(ctx) { this.ctx = ctx; } }\n' +
        'export function scrubbedParentEnv() { return { PATH: "/usr/bin:/bin" }; }\n',
    );
  const sandboxStubUrl =
    'data:text/javascript,' +
    encodeURIComponent(
      'export class SandboxProvider { constructor(ctx) { this.ctx = ctx; } }\n' +
        'export function writableRoots() { return []; }\n',
    );
  return registerHooks({
    resolve(specifier, context, nextResolve) {
      if (specifier === '@deepseek-ai/dsh-subprocess') {
        return { url: stubUrl, format: 'module', shortCircuit: true };
      }
      if (specifier === '@deepseek-ai/dsh-sandbox') {
        return { url: sandboxStubUrl, format: 'module', shortCircuit: true };
      }
      return nextResolve(specifier, context);
    },
  });
}

async function readStreamText(stream) {
  const chunks = [];
  for await (const chunk of stream) {
    chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
  }
  return Buffer.concat(chunks).toString('utf8');
}

function saveEnv(keys) {
  const prev = {};
  for (const k of keys) prev[k] = process.env[k];
  return () => {
    for (const k of keys) {
      if (prev[k] === undefined) delete process.env[k];
      else process.env[k] = prev[k];
    }
  };
}

test('ios-ish-subprocess-plugin keeps native rg working and degrades shell/PTY cleanly when iSH is disabled', async () => {
  const hook = installDshStubs();
  const restoreEnv = saveEnv([
    'IOS_NATIVE_RPC_PORT',
    'IOS_NATIVE_RPC_TOKEN',
    'GRASSBAG_IOS_ISH_AVAILABLE',
    'GRASSBAG_IOS_EXECUTOR_MODE',
  ]);
  let rpcHits = 0;
  const server = http.createServer((req, res) => {
    rpcHits += 1;
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: true }));
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-no-ish-'));

  try {
    fs.writeFileSync(path.join(tmp, 'note.txt'), 'alpha\nbeta match\ngamma\n', 'utf8');
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = 'test-token';
    process.env.GRASSBAG_IOS_ISH_AVAILABLE = '0';
    process.env.GRASSBAG_IOS_EXECUTOR_MODE = 'nodemobile-only';

    const { GrassBagIosIshSubprocessRuntime, IOS_ISH_DISABLED_MESSAGE, isIshDisabled } = await import(
      `./ios-ish-subprocess-plugin.mjs?t=noish-${Date.now()}`
    );
    assert.equal(IOS_ISH_DISABLED_MESSAGE, EXPECTED_DISABLED_MSG);
    assert.equal(isIshDisabled({ GRASSBAG_IOS_ISH_AVAILABLE: '0' }), true);
    assert.equal(isIshDisabled({ GRASSBAG_IOS_EXECUTOR_MODE: 'nodemobile-only' }), true);
    assert.equal(isIshDisabled({ GRASSBAG_IOS_ISH_AVAILABLE: '1' }), false);

    const runtime = new GrassBagIosIshSubprocessRuntime({ effect() {} });

    // 1. Native rg still succeeds with 0 RPC hits
    const rg = runtime.spawn({ argv: ['rg', '-n', 'match', 'note.txt'], cwd: tmp });
    const rgRes = await rg.done;
    assert.equal(rgRes.exitCode, 0);
    assert.equal(rg.readStdout(0).text.trim(), '2:beta match');
    assert.equal(rpcHits, 0);

    // 2. Shell command & pipelines execute natively via built-in Unix commands with 0 RPC hits
    const sh = runtime.spawn({ argv: ['/bin/sh', '-c', 'echo hi && cat note.txt | grep match | wc -l'], cwd: tmp });
    const shRes = await sh.done;
    assert.equal(shRes.exitCode, 0);
    assert.equal(sh.readStdout(0).text.trim(), 'hi\n1');
    assert.equal(rpcHits, 0);

    // 2b. resolveExecutable maps builtin commands (including python3) to /usr/local/bin/<cmd> in nodemobile-only mode
    assert.equal(await runtime.resolveExecutable('jq'), '/usr/local/bin/jq');
    assert.equal(await runtime.resolveExecutable('python3'), '/usr/local/bin/python3');
    assert.equal(await runtime.resolveExecutable('sh'), '/bin/sh');

    // 3. Unsupported heavy native binaries (apk/gcc/docker) fail fast with Chinese message + builtin list and 0 RPC hits
    const apk = runtime.spawn({ argv: ['apk', 'add', 'git'], cwd: tmp });
    const apkRes = await apk.done;
    assert.equal(apkRes.exitCode, 127);
    const apkErr = apk.readStderr(0).text;
    assert.match(apkErr, new RegExp(EXPECTED_DISABLED_MSG.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')));
    assert.match(apkErr, /未内建命令: apk/);
    assert.match(apkErr, /已支持内建常用命令/);
    assert.equal(rpcHits, 0);

    const docker = runtime.spawn({ argv: ['/bin/sh', '-c', 'docker --version'], cwd: tmp });
    const dockerRes = await docker.done;
    assert.equal(dockerRes.exitCode, 127);
    assert.match(docker.readStderr(0).text, /未内建命令: docker/);
    assert.equal(rpcHits, 0);

    // 4. PTY terminal fails fast with Chinese message and 0 RPC hits
    const term = await runtime.spawnTerminal({ cwd: tmp, cols: 80, rows: 24 });
    const [termText, termRes] = await Promise.all([readStreamText(term.output), term.done]);
    assert.equal(termRes.exitCode, 127);
    assert.ok(termText.includes(EXPECTED_DISABLED_MSG));
    await term.terminate();
    assert.equal(rpcHits, 0);

    // 5. python3 routes through native loopback /v1/python/exec bridge
    const py = runtime.spawn({ argv: ['/bin/sh', '-c', 'python3 -V'], cwd: tmp });
    const pyRes = await py.done;
    assert.equal(pyRes.exitCode, 0);
    assert.equal(rpcHits, 1);
  } finally {
    hook.deregister();
    restoreEnv();
    fs.rmSync(tmp, { recursive: true, force: true });
    await new Promise((resolve) => server.close(resolve));
  }
});

test('ios-ish-subprocess-plugin handles RPC pty-stream error event and missing RPC config without hanging', async () => {
  const hook = installDshStubs();
  const restoreEnv = saveEnv([
    'IOS_NATIVE_RPC_PORT',
    'IOS_NATIVE_RPC_TOKEN',
    'GRASSBAG_IOS_ISH_AVAILABLE',
    'GRASSBAG_IOS_EXECUTOR_MODE',
  ]);
  const server = http.createServer((req, res) => {
    if (req.url === '/v1/ish/pty-stream') {
      res.writeHead(200, { 'Content-Type': 'application/x-ndjson', Connection: 'close' });
      res.write(`${JSON.stringify({ type: 'error', error: EXPECTED_DISABLED_MSG, exitCode: 127 })}\n`);
      res.write(`${JSON.stringify({ type: 'exit', exitCode: 127 })}\n`);
      res.end();
      return;
    }
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: true }));
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  try {
    delete process.env.GRASSBAG_IOS_ISH_AVAILABLE;
    delete process.env.GRASSBAG_IOS_EXECUTOR_MODE;
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = 'test-token';

    const { GrassBagIosIshSubprocessRuntime } = await import(
      `./ios-ish-subprocess-plugin.mjs?t=ptyerr-${Date.now()}`
    );
    const runtime = new GrassBagIosIshSubprocessRuntime({ effect() {} });

    const term = await runtime.spawnTerminal({ cwd: os.tmpdir(), cols: 80, rows: 24 });
    const [termText, termRes] = await Promise.all([readStreamText(term.output), term.done]);
    assert.equal(termRes.exitCode, 127);
    assert.ok(termText.includes(EXPECTED_DISABLED_MSG));

    // Missing RPC config must not throw unhandled rejection on spawn or spawnTerminal
    delete process.env.IOS_NATIVE_RPC_PORT;
    delete process.env.IOS_NATIVE_RPC_TOKEN;
    const sh = runtime.spawn({ argv: ['uname', '-a'], cwd: os.tmpdir() });
    const shRes = await sh.done;
    assert.equal(shRes.exitCode, 127);
    assert.ok(sh.readStderr(0).text.length > 0);

    const term2 = await runtime.spawnTerminal({ cwd: os.tmpdir(), cols: 80, rows: 24 });
    const [term2Text, term2Res] = await Promise.all([readStreamText(term2.output), term2.done]);
    assert.equal(term2Res.exitCode, 127);
    assert.ok(term2Text.includes(EXPECTED_DISABLED_MSG));
  } finally {
    hook.deregister();
    restoreEnv();
    await new Promise((resolve) => server.close(resolve));
  }
});

test('ios-ish-subprocess-plugin spawn() with open stdin pipe unblocks on kill/terminate/abort/disposeAll and enforces stdin size cap', async () => {
  const hook = installDshStubs();
  const restoreEnv = saveEnv([
    'GRASSBAG_IOS_ISH_AVAILABLE',
    'GRASSBAG_IOS_EXECUTOR_MODE',
  ]);
  try {
    process.env.GRASSBAG_IOS_ISH_AVAILABLE = '0';
    process.env.GRASSBAG_IOS_EXECUTOR_MODE = 'nodemobile-only';

    const { GrassBagIosIshSubprocessRuntime, MAX_STDIN_BYTES } = await import(
      `./ios-ish-subprocess-plugin.mjs?t=stdin-${Date.now()}`
    );
    const runtime = new GrassBagIosIshSubprocessRuntime({ effect() {} });

    // 1. kill() while stdin pipe is open must resolve promptly without leaking this.running
    const hKill = runtime.spawn({ argv: ['/bin/sh', '-c', 'cat'], cwd: os.tmpdir(), stdio: { stdin: 'pipe' } });
    hKill.stdin.write('partial');
    hKill.kill('SIGKILL');
    const killRes = await hKill.done;
    assert.deepEqual(killRes, { exitCode: null, signal: 'SIGKILL' });
    assert.equal(hKill.stdin.destroyed, true);
    hKill.stdin.write('after-destroy');
    assert.equal(runtime.running.size, 0);

    // 2. terminate() while stdin pipe is open must not deadlock
    const hTerm = runtime.spawn({ argv: ['/bin/sh', '-c', 'cat'], cwd: os.tmpdir(), stdio: { stdin: 'pipe' } });
    await hTerm.terminate();
    assert.deepEqual(await hTerm.done, { exitCode: null, signal: 'SIGTERM' });
    assert.equal(runtime.running.size, 0);

    // 3. external signal abort while stdin pipe is open must resolve and remove abort listener
    const ac = new AbortController();
    const hAbort = runtime.spawn({
      argv: ['/bin/sh', '-c', 'cat'],
      cwd: os.tmpdir(),
      stdio: { stdin: 'pipe' },
      signal: ac.signal,
    });
    ac.abort();
    const abortRes = await hAbort.done;
    assert.deepEqual(abortRes, { exitCode: null, signal: 'SIGTERM' });
    assert.equal(getEventListeners(ac.signal, 'abort').length, 0);
    assert.equal(runtime.running.size, 0);

    // 4. disposeAll() must not deadlock when a spawned process has an open stdin pipe
    const hDispose = runtime.spawn({ argv: ['/bin/sh', '-c', 'cat'], cwd: os.tmpdir(), stdio: { stdin: 'pipe' } });
    assert.equal(runtime.running.size, 1);
    await runtime.disposeAll();
    assert.deepEqual(await hDispose.done, { exitCode: null, signal: 'SIGTERM' });
    assert.equal(runtime.running.size, 0);

    // 5. Pipe stdin exceeding MAX_STDIN_BYTES fails safely with non-zero exitCode
    const hOverPipe = runtime.spawn({ argv: ['/bin/sh', '-c', 'cat'], cwd: os.tmpdir(), stdio: { stdin: 'pipe' } });
    const chunk = Buffer.alloc(1024 * 1024, 0x61);
    for (let i = 0; i < Math.floor(MAX_STDIN_BYTES / chunk.length) + 1; i += 1) {
      hOverPipe.stdin.write(chunk);
    }
    const overPipeRes = await hOverPipe.done;
    assert.equal(overPipeRes.exitCode, 1);
    assert.match(hOverPipe.readStderr(0).text, /stdin exceeded maximum size/);
    assert.equal(hOverPipe.stdin.destroyed, true);
    assert.equal(runtime.running.size, 0);

    // 6. Inline buffer stdin exceeding MAX_STDIN_BYTES fails safely without unhandled rejection
    const hOverData = runtime.spawn({
      argv: ['/bin/sh', '-c', 'cat'],
      cwd: os.tmpdir(),
      stdio: { stdin: { data: Buffer.alloc(MAX_STDIN_BYTES + 1, 0x62) } },
    });
    const overDataRes = await hOverData.done;
    assert.equal(overDataRes.exitCode, 1);
    assert.match(hOverData.readStderr(0).text, /stdin exceeded maximum size/);
    assert.equal(runtime.running.size, 0);
  } finally {
    hook.deregister();
    restoreEnv();
  }
});

test('ios-ish-subprocess-plugin spawnTerminal() hardens pre-abort, socket/listener cleanup, non-2xx status, and NDJSON line cap', async () => {
  const hook = installDshStubs();
  const restoreEnv = saveEnv([
    'IOS_NATIVE_RPC_PORT',
    'IOS_NATIVE_RPC_TOKEN',
    'GRASSBAG_IOS_ISH_AVAILABLE',
    'GRASSBAG_IOS_EXECUTOR_MODE',
  ]);

  let mode = 'keep-open';
  let ptyStreamHits = 0;
  let ptyCloseHits = 0;
  let streamClosedResolve = null;
  let streamClosedPromise = Promise.resolve();
  const openResponses = new Set();

  const resetStreamClosed = () => {
    streamClosedPromise = new Promise((resolve) => {
      streamClosedResolve = resolve;
    });
  };

  const server = http.createServer((req, res) => {
    if (req.url === '/v1/ish/pty-close') {
      ptyCloseHits += 1;
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: true }));
      return;
    }
    if (req.url === '/v1/ish/pty-stream') {
      ptyStreamHits += 1;
      openResponses.add(res);
      res.on('close', () => {
        openResponses.delete(res);
        streamClosedResolve?.();
      });

      if (mode === 'status-401') {
        res.writeHead(401, { 'Content-Type': 'application/json' }).end(JSON.stringify({ error: 'unauthorized' }));
        return;
      }
      if (mode === 'status-500') {
        res.writeHead(500, { 'Content-Type': 'text/plain' }).end('internal error');
        return;
      }
      if (mode === 'exit-keep-open') {
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson' });
        res.write(`${JSON.stringify({ type: 'data', dataBase64: Buffer.from('hello').toString('base64') })}\n`);
        res.write(`${JSON.stringify({ type: 'exit', exitCode: 0 })}\n`);
        // Intentionally do not call res.end() to verify client destroys socket on exit
        return;
      }
      if (mode === 'keep-open') {
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson' });
        res.write(`${JSON.stringify({ type: 'data', dataBase64: Buffer.from('ready').toString('base64') })}\n`);
        return;
      }
      if (mode === 'ndjson-unbounded-no-newline') {
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson' });
        const bigChunk = 'x'.repeat(256 * 1024);
        for (let i = 0; i < 10; i += 1) {
          if (res.destroyed) break;
          res.write(bigChunk);
        }
        return;
      }
      if (mode === 'ndjson-oversized-line') {
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson' });
        const bigLine = `${'y'.repeat(2 * 1024 * 1024 + 64)}\n`;
        res.write(bigLine);
        return;
      }
    }
    res.writeHead(404).end();
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  try {
    delete process.env.GRASSBAG_IOS_ISH_AVAILABLE;
    delete process.env.GRASSBAG_IOS_EXECUTOR_MODE;
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = 'test-token';

    const { GrassBagIosIshSubprocessRuntime } = await import(
      `./ios-ish-subprocess-plugin.mjs?t=ptyharden-${Date.now()}`
    );
    const runtime = new GrassBagIosIshSubprocessRuntime({ effect() {} });

    // 1. Pre-aborted signal converges immediately without hitting /v1/ish/pty-stream
    const preAborted = new AbortController();
    preAborted.abort();
    const termPre = await runtime.spawnTerminal({ cwd: os.tmpdir(), signal: preAborted.signal });
    const [preText, preRes] = await Promise.all([readStreamText(termPre.output), termPre.done]);
    assert.deepEqual(preRes, { exitCode: null, signal: 'SIGHUP' });
    assert.equal(preText, '');
    assert.equal(ptyStreamHits, 0);
    assert.equal(ptyCloseHits, 0);
    assert.equal(getEventListeners(preAborted.signal, 'abort').length, 0);
    assert.equal(runtime.running.size, 0);

    // 2. Exit event destroys underlying HTTP socket and removes abort listener even when server keeps socket open
    mode = 'exit-keep-open';
    resetStreamClosed();
    const acExit = new AbortController();
    const termExit = await runtime.spawnTerminal({ cwd: os.tmpdir(), signal: acExit.signal });
    const [exitText, exitRes] = await Promise.all([readStreamText(termExit.output), termExit.done]);
    await streamClosedPromise;
    assert.equal(exitText, 'hello');
    assert.deepEqual(exitRes, { exitCode: 0, signal: null });
    assert.equal(getEventListeners(acExit.signal, 'abort').length, 0);
    assert.equal(runtime.running.size, 0);

    // 3. terminate() destroys open HTTP stream socket and cleans up abort listener
    mode = 'keep-open';
    resetStreamClosed();
    const acTerm = new AbortController();
    const termKill = await runtime.spawnTerminal({ cwd: os.tmpdir(), signal: acTerm.signal });
    const firstChunk = await new Promise((resolve) => termKill.output.once('data', (c) => resolve(c.toString('utf8'))));
    assert.equal(firstChunk, 'ready');
    const closeBefore = ptyCloseHits;
    await termKill.terminate();
    await streamClosedPromise;
    assert.deepEqual(await termKill.done, { exitCode: null, signal: 'SIGTERM' });
    assert.equal(ptyCloseHits, closeBefore + 1);
    assert.equal(getEventListeners(acTerm.signal, 'abort').length, 0);
    assert.equal(runtime.running.size, 0);

    // 4. signal abort destroys open HTTP stream socket and settles cleanly
    mode = 'keep-open';
    resetStreamClosed();
    const acAbort = new AbortController();
    const termAbort = await runtime.spawnTerminal({ cwd: os.tmpdir(), signal: acAbort.signal });
    await new Promise((resolve) => termAbort.output.once('data', resolve));
    acAbort.abort();
    const abortRes = await termAbort.done;
    await streamClosedPromise;
    assert.deepEqual(abortRes, { exitCode: null, signal: 'SIGHUP' });
    assert.equal(getEventListeners(acAbort.signal, 'abort').length, 0);
    assert.equal(runtime.running.size, 0);

    // 5. Non-2xx HTTP status (401 and 500) must end with non-zero exitCode (not 0)
    for (const [statusMode, statusCode] of [['status-401', '401'], ['status-500', '500']]) {
      mode = statusMode;
      const acStatus = new AbortController();
      const termErr = await runtime.spawnTerminal({ cwd: os.tmpdir(), signal: acStatus.signal });
      const [errText, errRes] = await Promise.all([readStreamText(termErr.output), termErr.done]);
      assert.equal(errRes.exitCode, 1);
      assert.match(errText, new RegExp(`HTTP error: ${statusCode}`));
      assert.equal(getEventListeners(acStatus.signal, 'abort').length, 0);
      assert.equal(runtime.running.size, 0);
    }

    // 6. NDJSON unbounded buffer without newline is terminated with non-zero exitCode and socket destroyed
    mode = 'ndjson-unbounded-no-newline';
    resetStreamClosed();
    const acNoNl = new AbortController();
    const termNoNl = await runtime.spawnTerminal({ cwd: os.tmpdir(), signal: acNoNl.signal });
    const [noNlText, noNlRes] = await Promise.all([readStreamText(termNoNl.output), termNoNl.done]);
    await streamClosedPromise;
    assert.equal(noNlRes.exitCode, 1);
    assert.match(noNlText, /NDJSON line buffer exceeded/);
    assert.equal(getEventListeners(acNoNl.signal, 'abort').length, 0);
    assert.equal(runtime.running.size, 0);

    // 7. NDJSON single oversized newline-terminated line is rejected before JSON.parse
    mode = 'ndjson-oversized-line';
    resetStreamClosed();
    const acBigLine = new AbortController();
    const termBigLine = await runtime.spawnTerminal({ cwd: os.tmpdir(), signal: acBigLine.signal });
    const [bigLineText, bigLineRes] = await Promise.all([readStreamText(termBigLine.output), termBigLine.done]);
    await streamClosedPromise;
    assert.equal(bigLineRes.exitCode, 1);
    assert.match(bigLineText, /NDJSON line buffer exceeded/);
    assert.equal(getEventListeners(acBigLine.signal, 'abort').length, 0);
    assert.equal(runtime.running.size, 0);
  } finally {
    hook.deregister();
    restoreEnv();
    for (const r of openResponses) {
      r.destroy();
    }
    await new Promise((resolve) => server.close(resolve));
  }
});
