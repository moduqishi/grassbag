import test from 'node:test';
import assert from 'node:assert/strict';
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
