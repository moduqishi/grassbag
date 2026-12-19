import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { PassThrough } from 'node:stream';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import zlib from 'node:zlib';

const shimsDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(shimsDir, '..', '..', '..');

test('ios-path-map translates host home, documents, and shared tmp bidirectionally', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-pathmap-'));
  const homeDir = path.join(tmp, 'home');
  const docsDir = path.join(tmp, 'Documents');
  const sharedTmpDir = path.join(tmp, 'shared-tmp');
  fs.mkdirSync(path.join(homeDir, 'workspace', 'demo'), { recursive: true });
  fs.mkdirSync(path.join(docsDir, 'notes'), { recursive: true });
  fs.mkdirSync(sharedTmpDir, { recursive: true });

  const prevHome = process.env.GRASSBAG_IOS_HOST_HOME;
  const prevDocs = process.env.DSH_IOS_DOCUMENTS;
  const prevTmp = process.env.GRASSBAG_IOS_SHARED_TMP;

  try {
    process.env.GRASSBAG_IOS_HOST_HOME = homeDir;
    process.env.DSH_IOS_DOCUMENTS = docsDir;
    process.env.GRASSBAG_IOS_SHARED_TMP = sharedTmpDir;

    const mod = await import(`./ios-path-map.mjs?t=${Date.now()}`);
    assert.equal(mod.hostPathToGuest(path.join(homeDir, 'workspace', 'demo')), '/root/workspace/demo');
    assert.equal(mod.hostPathToGuest(path.join(docsDir, 'notes')), '/var/grassbag/documents/notes');
    assert.equal(mod.hostPathToGuest(sharedTmpDir), '/tmp/grassbag-shared');

    assert.equal(mod.guestPathToHost('/root/workspace/demo'), path.join(homeDir, 'workspace', 'demo'));
    assert.equal(mod.guestPathToHost('/var/grassbag/documents/notes'), path.join(docsDir, 'notes'));
    assert.equal(
      mod.translateArgForGuest(`--cwd=${path.join(homeDir, 'workspace', 'demo')}`),
      '--cwd=/root/workspace/demo',
    );
  } finally {
    if (prevHome === undefined) delete process.env.GRASSBAG_IOS_HOST_HOME;
    else process.env.GRASSBAG_IOS_HOST_HOME = prevHome;
    if (prevDocs === undefined) delete process.env.DSH_IOS_DOCUMENTS;
    else process.env.DSH_IOS_DOCUMENTS = prevDocs;
    if (prevTmp === undefined) delete process.env.GRASSBAG_IOS_SHARED_TMP;
    else process.env.GRASSBAG_IOS_SHARED_TMP = prevTmp;
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-ish-rpc streams NDJSON stdout/stderr/exit from native loopback RPC bridge', async () => {
  const token = 'test-ios-rpc-secret-token';
  let capturedReq = null;

  const server = http.createServer((req, res) => {
    assert.equal(req.headers.authorization, `Bearer ${token}`);
    let body = '';
    req.setEncoding('utf8');
    req.on('data', (c) => {
      body += c;
    });
    req.on('end', () => {
      capturedReq = { url: req.url, json: JSON.parse(body) };
      if (req.url === '/v1/ish/exec-stream') {
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson', Connection: 'close' });
        res.write(`${JSON.stringify({ type: 'stdout', dataBase64: Buffer.from('alpine-ok\n').toString('base64') })}\n`);
        res.write(`${JSON.stringify({ type: 'stderr', dataBase64: Buffer.from('warn-1\n').toString('base64') })}\n`);
        res.write(`${JSON.stringify({ type: 'exit', exitCode: 0, signal: null })}\n`);
        res.end();
        return;
      }
      res.writeHead(404).end();
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  const prevPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevTok = process.env.IOS_NATIVE_RPC_TOKEN;
  try {
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = token;

    const { spawnIshCommand } = await import(`./ios-ish-rpc.mjs?t=${Date.now()}`);
    const outChunks = [];
    const errChunks = [];

    const handle = spawnIshCommand({
      argv: ['/bin/sh', '-c', 'uname -a'],
      cwd: '/root/workspace',
      env: { PATH: '/usr/local/bin:/usr/bin:/bin' },
      onStdout: (buf) => outChunks.push(buf),
      onStderr: (buf) => errChunks.push(buf),
    });
    const exitRes = await handle.done;

    assert.match(handle.jobId, /^ish-/);
    assert.equal(Buffer.concat(outChunks).toString('utf8'), 'alpine-ok\n');
    assert.equal(Buffer.concat(errChunks).toString('utf8'), 'warn-1\n');
    assert.equal(exitRes.exitCode, 0);
    assert.equal(capturedReq.url, '/v1/ish/exec-stream');
    assert.deepEqual(capturedReq.json.argv, ['/bin/sh', '-c', 'uname -a']);
    assert.equal(capturedReq.json.cwd, '/root/workspace');
  } finally {
    if (prevPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevPort;
    if (prevTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevTok;
    await new Promise((resolve) => server.close(resolve));
  }
});

test('fakefsify.py builds valid iSH user_version=3 sqlite meta.db + data store', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-fakefsify-'));
  try {
    const srcRoot = path.join(tmp, 'src');
    fs.mkdirSync(path.join(srcRoot, 'bin'), { recursive: true });
    fs.mkdirSync(path.join(srcRoot, 'etc'), { recursive: true });
    fs.writeFileSync(path.join(srcRoot, 'bin', 'busybox'), '#!/bin/sh\necho ok\n', { mode: 0o755 });
    fs.symlinkSync('busybox', path.join(srcRoot, 'bin', 'sh'));
    fs.writeFileSync(path.join(srcRoot, 'etc', 'alpine-release'), '3.21.3\n', { mode: 0o644 });

    const tarGz = path.join(tmp, 'minirootfs.tar.gz');
    execFileSync('tar', ['-czf', tarGz, '-C', srcRoot, '.']);

    const outFakefs = path.join(tmp, 'alpine.fakefs');
    execFileSync('python3', [path.join(repoRoot, 'runtime', 'scripts', 'fakefsify.py'), tarGz, outFakefs]);

    assert.equal(fs.existsSync(path.join(outFakefs, 'meta.db')), true);
    assert.equal(fs.existsSync(path.join(outFakefs, 'data', 'bin', 'busybox')), true);
    assert.equal(fs.readFileSync(path.join(outFakefs, 'data', 'bin', 'sh'), 'utf8'), 'busybox');

    // Verify SQLite schema pragma user_version == 3 and stat struct encoding via python3 sqlite3
    const checkOut = execFileSync(
      'python3',
      [
        '-c',
        `
import sqlite3, struct, sys
conn = sqlite3.connect(sys.argv[1])
uv = conn.execute("pragma user_version").fetchone()[0]
assert uv == 3, f"unexpected user_version={uv}"
row = conn.execute("select stat from paths join stats using (inode) where path = ?", (b"/bin/busybox",)).fetchone()
assert row is not None, "missing /bin/busybox in paths"
mode, uid, gid, rdev = struct.unpack("<IIII", row[0])
assert (mode & 0o777) == 0o755, f"unexpected mode={oct(mode)}"
sym = conn.execute("select stat from paths join stats using (inode) where path = ?", (b"/bin/sh",)).fetchone()
assert sym is not None, "missing /bin/sh in paths"
smode, _, _, _ = struct.unpack("<IIII", sym[0])
assert (smode & 0o170000) == 0o120000, f"expected S_IFLNK, got {oct(smode)}"
print("FAKEFS_SQLITE_OK")
`,
        path.join(outFakefs, 'meta.db'),
      ],
      { encoding: 'utf8' },
    );
    assert.match(checkOut, /FAKEFS_SQLITE_OK/);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-ish-rpc returns non-zero exit code when stream closes without exit event', async () => {
  const token = 'test-ios-rpc-trunc-token';
  let mode = 'eof';

  const server = http.createServer((req, res) => {
    assert.equal(req.headers.authorization, `Bearer ${token}`);
    req.resume();
    req.on('end', () => {
      if (req.url === '/v1/ish/exec-stream') {
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson', Connection: 'close' });
        res.write(`${JSON.stringify({ type: 'stdout', dataBase64: Buffer.from('partial-out\n').toString('base64') })}\n`);
        if (mode === 'eof') {
          res.end();
        } else {
          setTimeout(() => res.socket?.destroy(), 20);
        }
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: true }));
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  const prevPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevTok = process.env.IOS_NATIVE_RPC_TOKEN;
  try {
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = token;

    const { spawnIshCommand } = await import(`./ios-ish-rpc.mjs?trunc=${Date.now()}`);

    // Case 1: clean HTTP EOF without an `exit` NDJSON event
    mode = 'eof';
    const out1 = [];
    const err1 = [];
    const h1 = spawnIshCommand({
      argv: ['/bin/sh', '-c', 'echo partial'],
      cwd: '/root/workspace',
      onStdout: (b) => out1.push(b),
      onStderr: (b) => err1.push(b),
    });
    const res1 = await h1.done;
    assert.equal(Buffer.concat(out1).toString('utf8'), 'partial-out\n');
    assert.equal(res1.exitCode, 1);
    assert.match(Buffer.concat(err1).toString('utf8'), /without exit event/i);

    // Case 2: abrupt TCP socket destroy without an `exit` NDJSON event
    mode = 'destroy';
    const err2 = [];
    const h2 = spawnIshCommand({
      argv: ['/bin/sh', '-c', 'echo partial'],
      cwd: '/root/workspace',
      onStderr: (b) => err2.push(b),
    });
    const res2 = await h2.done;
    assert.equal(res2.exitCode, 1);
    assert.ok(Buffer.concat(err2).toString('utf8').length > 0);
  } finally {
    if (prevPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevPort;
    if (prevTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevTok;
    await new Promise((resolve) => server.close(resolve));
  }
});

test('ios-node-supervisor runInlineNodeScript resolves cwd relative paths with special chars and delivers stdin', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-inline-'));
  try {
    const specialDir = path.join(tmp, 'dir with spaces #1 ?q %25');
    fs.mkdirSync(specialDir, { recursive: true });
    const scriptName = 'hello world #2 ?a=1 %20.mjs';
    fs.writeFileSync(
      path.join(specialDir, scriptName),
      `
        import fs from 'node:fs';
        const chunks = [];
        for await (const chunk of process.stdin) {
          chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
        }
        const input = Buffer.concat(chunks).toString('utf8');
        process.stdout.write(JSON.stringify({
          arg1: process.argv[2] || '',
          stdin: input,
        }));
      `,
      'utf8',
    );

    const { runInlineNodeScript } = await import('./ios-node-supervisor.mjs');
    const res = await runInlineNodeScript({
      argv: [scriptName, 'flag-ok'],
      cwd: specialDir,
      stdinText: 'piped-stdin-payload-中文',
    });

    assert.equal(res.ok, true);
    assert.equal(res.exitCode, 0);
    assert.equal(res.stderr, '');
    const parsed = JSON.parse(res.stdout);
    assert.equal(parsed.arg1, 'flag-ok');
    assert.equal(parsed.stdin, 'piped-stdin-payload-中文');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-node-supervisor runInlineNodeScript strips internal supervisor and native RPC secrets from worker env', async () => {
  const prevSupTok = process.env.GRASSBAG_IOS_SUPERVISOR_TOKEN;
  const prevSupPort = process.env.GRASSBAG_IOS_SUPERVISOR_PORT;
  const prevRpcTok = process.env.IOS_NATIVE_RPC_TOKEN;
  const prevRpcPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevBridgeTok = process.env.GBRIDGE_TOKEN;
  try {
    process.env.GRASSBAG_IOS_SUPERVISOR_TOKEN = 'super-secret-supervisor-tok';
    process.env.GRASSBAG_IOS_SUPERVISOR_PORT = '19999';
    process.env.IOS_NATIVE_RPC_TOKEN = 'super-secret-rpc-tok';
    process.env.IOS_NATIVE_RPC_PORT = '19998';
    process.env.GBRIDGE_TOKEN = 'super-secret-gbridge-tok';

    const { runInlineNodeScript, sanitizeInlineWorkerEnv } = await import('./ios-node-supervisor.mjs');

    const cleaned = sanitizeInlineWorkerEnv({
      USER_SAFE_VAR: 'visible-value',
      GRASSBAG_IOS_SUPERVISOR_TOKEN: 'injected-tok',
      IOS_NATIVE_RPC_TOKEN: 'injected-rpc',
    });
    assert.equal(cleaned.USER_SAFE_VAR, 'visible-value');
    assert.equal(cleaned.GRASSBAG_IOS_SUPERVISOR_TOKEN, undefined);
    assert.equal(cleaned.GRASSBAG_IOS_SUPERVISOR_PORT, undefined);
    assert.equal(cleaned.IOS_NATIVE_RPC_TOKEN, undefined);
    assert.equal(cleaned.IOS_NATIVE_RPC_PORT, undefined);
    assert.equal(cleaned.GBRIDGE_TOKEN, undefined);

    const res = await runInlineNodeScript({
      argv: [
        '-e',
        'process.stdout.write(JSON.stringify({ sup: process.env.GRASSBAG_IOS_SUPERVISOR_TOKEN || null, rpc: process.env.IOS_NATIVE_RPC_TOKEN || null, bridge: process.env.GBRIDGE_TOKEN || null, safe: process.env.USER_SAFE_VAR || null }))',
      ],
      env: { USER_SAFE_VAR: 'hello-worker' },
    });

    assert.equal(res.ok, true);
    assert.equal(res.exitCode, 0);
    const out = JSON.parse(res.stdout);
    assert.deepEqual(out, {
      sup: null,
      rpc: null,
      bridge: null,
      safe: 'hello-worker',
    });
  } finally {
    if (prevSupTok === undefined) delete process.env.GRASSBAG_IOS_SUPERVISOR_TOKEN;
    else process.env.GRASSBAG_IOS_SUPERVISOR_TOKEN = prevSupTok;
    if (prevSupPort === undefined) delete process.env.GRASSBAG_IOS_SUPERVISOR_PORT;
    else process.env.GRASSBAG_IOS_SUPERVISOR_PORT = prevSupPort;
    if (prevRpcTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevRpcTok;
    if (prevRpcPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevRpcPort;
    if (prevBridgeTok === undefined) delete process.env.GBRIDGE_TOKEN;
    else process.env.GBRIDGE_TOKEN = prevBridgeTok;
  }
});

test('ios-node-supervisor runInlineNodeScript terminates hung worker on timeout and caps output size', async () => {
  const { runInlineNodeScript } = await import('./ios-node-supervisor.mjs');

  const timeoutRes = await runInlineNodeScript({
    argv: ['-e', 'setInterval(() => {}, 1000);'],
    timeoutMs: 250,
  });
  assert.equal(timeoutRes.ok, false);
  assert.equal(timeoutRes.timedOut, true);
  assert.equal(timeoutRes.exitCode, 124);
  assert.match(timeoutRes.stderr, /timed out/i);

  const capRes = await runInlineNodeScript({
    argv: [
      '-e',
      'process.stdout.write("A".repeat(4096)); process.stderr.write("E".repeat(4096));',
    ],
    maxOutputBytes: 512,
  });
  assert.equal(capRes.ok, true);
  assert.equal(capRes.exitCode, 0);
  assert.equal(capRes.stdoutTruncated, true);
  assert.equal(capRes.stderrTruncated, true);
  assert.match(capRes.stdout, /\[output truncated: exceeded 512 bytes\]/);
  assert.match(capRes.stderr, /\[output truncated: exceeded 512 bytes\]/);
  assert.ok(Buffer.byteLength(capRes.stdout, 'utf8') < 700);
  assert.ok(Buffer.byteLength(capRes.stderr, 'utf8') < 700);
});

test('ios-ish-rpc truncates oversized NDJSON lines (> 512 KiB) and continues streaming', async () => {
  const token = 'test-ios-rpc-oversized-line-token';
  const server = http.createServer((req, res) => {
    req.resume();
    req.on('end', () => {
      if (req.url === '/v1/ish/exec-stream') {
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson', Connection: 'close' });
        // Stream > 512 KiB without any newline, then terminate line and emit valid stdout + exit
        const chunk = 'A'.repeat(64 * 1024);
        for (let i = 0; i < 10; i += 1) {
          res.write(chunk);
        }
        res.write('\n');
        res.write(`${JSON.stringify({ type: 'stdout', dataBase64: Buffer.from('after-giant\n').toString('base64') })}\n`);
        res.write(`${JSON.stringify({ type: 'exit', exitCode: 0, signal: null })}\n`);
        res.end();
        return;
      }
      res.writeHead(200).end('{}');
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const prevPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevTok = process.env.IOS_NATIVE_RPC_TOKEN;
  try {
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = token;

    const { spawnIshCommand, MAX_NDJSON_LINE_BYTES } = await import(`./ios-ish-rpc.mjs?oversize=${Date.now()}`);
    assert.equal(MAX_NDJSON_LINE_BYTES, 512 * 1024);

    const outChunks = [];
    const errChunks = [];
    const handle = spawnIshCommand({
      argv: ['/bin/sh', '-c', 'echo big'],
      cwd: '/root/workspace',
      onStdout: (b) => outChunks.push(b),
      onStderr: (b) => errChunks.push(b),
    });
    const exitRes = await handle.done;
    assert.equal(exitRes.exitCode, 0);
    assert.equal(Buffer.concat(outChunks).toString('utf8'), 'after-giant\n');
    assert.match(Buffer.concat(errChunks).toString('utf8'), /Oversized NDJSON stream line truncated/i);
  } finally {
    if (prevPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevPort;
    if (prevTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevTok;
    await new Promise((resolve) => server.close(resolve));
  }
});

test('ios-ish-rpc destroys request on AbortSignal and suppresses callbacks after settlement', async () => {
  const token = 'test-ios-rpc-abort-token';
  let killCalled = false;
  let execSocketClosed = false;
  let activeRes = null;

  const server = http.createServer((req, res) => {
    let body = '';
    req.setEncoding('utf8');
    req.on('data', (c) => {
      body += c;
    });
    req.on('end', () => {
      if (req.url === '/v1/ish/exec-stream') {
        activeRes = res;
        res.writeHead(200, { 'Content-Type': 'application/x-ndjson' });
        res.write(`${JSON.stringify({ type: 'stdout', dataBase64: Buffer.from('before-abort\n').toString('base64') })}\n`);
        req.on('close', () => {
          execSocketClosed = true;
        });
        return;
      }
      if (req.url === '/v1/ish/kill') {
        killCalled = true;
        res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: true }));
        return;
      }
      res.writeHead(404).end();
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const prevPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevTok = process.env.IOS_NATIVE_RPC_TOKEN;
  try {
    process.env.IOS_NATIVE_RPC_PORT = String(port);
    process.env.IOS_NATIVE_RPC_TOKEN = token;

    const { spawnIshCommand } = await import(`./ios-ish-rpc.mjs?abort=${Date.now()}`);
    const controller = new AbortController();
    const outChunks = [];
    const errChunks = [];
    let settled = false;
    let callbacksAfterSettle = 0;

    const handle = spawnIshCommand({
      argv: ['/bin/sh', '-c', 'sleep 30'],
      cwd: '/root/workspace',
      signal: controller.signal,
      onStdout: (b) => {
        if (settled) callbacksAfterSettle += 1;
        outChunks.push(b);
        controller.abort();
      },
      onStderr: (b) => {
        if (settled) callbacksAfterSettle += 1;
        errChunks.push(b);
      },
    });

    const outcome = await handle.done;
    settled = true;
    // Try writing more data on server side after client settled
    try {
      activeRes?.write(`${JSON.stringify({ type: 'stdout', dataBase64: Buffer.from('late\n').toString('base64') })}\n`);
      activeRes?.end();
    } catch {}
    await new Promise((r) => setTimeout(r, 80));

    assert.equal(outcome.exitCode, null);
    assert.equal(outcome.signal, 'SIGTERM');
    assert.equal(Buffer.concat(outChunks).toString('utf8'), 'before-abort\n');
    assert.equal(callbacksAfterSettle, 0);
    assert.equal(execSocketClosed, true, 'AbortSignal must destroy active HTTP stream request');
    assert.equal(killCalled, true, 'AbortSignal must invoke /v1/ish/kill');
  } finally {
    if (prevPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevPort;
    if (prevTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevTok;
    try {
      activeRes?.destroy();
    } catch {}
    await new Promise((resolve) => server.close(resolve));
  }
});

test('ios-node-supervisor attachLineReader caps oversized lines at 512 KiB and flushes', async () => {
  const { attachLineReader, MAX_LOG_LINE_BYTES } = await import('./ios-node-supervisor.mjs');
  assert.equal(MAX_LOG_LINE_BYTES, 512 * 1024);

  const stream = new PassThrough();
  const lines = [];
  attachLineReader(stream, (line) => lines.push(line), { prefix: '[out] ', maxLineBytes: 1024 });

  stream.write('normal-1\n');
  stream.write('X'.repeat(800));
  stream.write('X'.repeat(800)); // exceeds 1024 -> flushes truncated line immediately
  stream.write('X'.repeat(2000)); // dropped until newline
  stream.write('\nnormal-2\n');
  stream.end();

  assert.equal(lines.length, 3);
  assert.equal(lines[0], '[out] normal-1');
  assert.match(lines[1], /^\[out\] X+\s\[line truncated\]$/);
  assert.ok(Buffer.byteLength(lines[1], 'utf8') < 1100);
  assert.equal(lines[2], '[out] normal-2');
});

test('ios-node-supervisor enforces constant-time bearer auth, rejects empty token, and handles oversized body safely', async () => {
  const { isAuthorizedBearer, createSupervisorServer } = await import('./ios-node-supervisor.mjs');

  assert.equal(isAuthorizedBearer('Bearer ', ''), false);
  assert.equal(isAuthorizedBearer('Bearer anything', ''), false);
  assert.equal(isAuthorizedBearer('', 'secret-token'), false);
  assert.equal(isAuthorizedBearer('Bearer short', 'secret-token'), false);
  assert.equal(isAuthorizedBearer('Bearer secret-tokeX', 'secret-token'), false);
  assert.equal(isAuthorizedBearer('Bearer secret-token', 'secret-token'), true);

  // Server with empty token must reject everything
  const emptyTokServer = createSupervisorServer('');
  await new Promise((resolve) => emptyTokServer.listen(0, '127.0.0.1', resolve));
  try {
    const { port } = emptyTokServer.address();
    const res = await fetch(`http://127.0.0.1:${port}/v1/health`, {
      headers: { authorization: 'Bearer ' },
    });
    assert.equal(res.status, 401);
  } finally {
    await new Promise((resolve) => emptyTokServer.close(resolve));
  }

  // Server with valid token handles auth + oversized body (> 2 MiB) without crashing
  const token = 'supervisor-secret-token-1234';
  const server = createSupervisorServer(token);
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  try {
    const { port } = server.address();

    const unauth = await fetch(`http://127.0.0.1:${port}/v1/health`, {
      headers: { authorization: 'Bearer wrong' },
    });
    assert.equal(unauth.status, 401);

    const ok = await fetch(`http://127.0.0.1:${port}/v1/health`, {
      headers: { authorization: `Bearer ${token}` },
    });
    assert.equal(ok.status, 200);
    const health = await ok.json();
    assert.equal(health.ok, true);

    // Send > 2 MiB body to trigger req.destroy() and ensure server stays alive and does not throw
    const oversizedPayload = Buffer.alloc(2 * 1024 * 1024 + 4096, 'a');
    await new Promise((resolve) => {
      const req = http.request(
        {
          host: '127.0.0.1',
          port,
          path: '/v1/worker/exec-node',
          method: 'POST',
          headers: {
            'content-type': 'application/json',
            'content-length': oversizedPayload.length,
            authorization: `Bearer ${token}`,
          },
        },
        (res) => {
          res.resume();
          res.on('end', resolve);
          res.on('close', resolve);
        },
      );
      req.on('error', () => resolve());
      req.end(oversizedPayload);
    });

    // Confirm server is still healthy after oversized body destruction
    const after = await fetch(`http://127.0.0.1:${port}/v1/health`, {
      headers: { authorization: `Bearer ${token}` },
    });
    assert.equal(after.status, 200);
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
});

test('ios-node-supervisor notifySwiftEvent drains responses and destroys timed-out requests', async () => {
  const { notifySwiftEvent } = await import('./ios-node-supervisor.mjs');
  let mode = 'normal';
  let normalFinished = false;
  let hungClosed = false;

  const server = http.createServer((req, res) => {
    req.resume();
    req.on('end', () => {
      if (mode === 'normal') {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ ok: true, pad: 'x'.repeat(32768) }));
        res.on('finish', () => {
          normalFinished = true;
        });
      } else {
        req.on('close', () => {
          hungClosed = true;
        });
        // Intentionally never respond to trigger timeout destruction
      }
    });
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  try {
    mode = 'normal';
    const req1 = notifySwiftEvent('test_event', { ok: true }, { port, token: 'tok', timeoutMs: 2_000 });
    await new Promise((resolve) => {
      req1.on('close', resolve);
    });
    assert.equal(normalFinished, true);

    mode = 'hang';
    const req2 = notifySwiftEvent('hung_event', { ok: true }, { port, token: 'tok', timeoutMs: 120 });
    await new Promise((resolve) => {
      req2.on('close', resolve);
    });
    assert.equal(req2.destroyed, true);
    await new Promise((r) => setTimeout(r, 50));
    assert.equal(hungClosed, true);
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
});

test('build-ios-runtime-bundle.sh --thin rejects lock overrides before touching output directory', () => {
  const script = path.join(repoRoot, 'runtime', 'scripts', 'build-ios-runtime-bundle.sh');
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-thin-guard-'));
  try {
    const cases = [
      { env: { DSH_VERSION: '99.99.99' }, args: ['--thin'], expect: /cannot override dshVersion/ },
      { env: { NODE_VERSION: '99.99.99' }, args: ['--thin'], expect: /cannot override nodeVersion/ },
      { env: { ALPINE_VERSION: '99.99.99' }, args: ['--thin'], expect: /cannot override alpineVersion/ },
      { env: {}, args: ['--thin', '--runtime-tag', 'ios-runtime-arm64-r999'], expect: /cannot override runtimeTag/ },
    ];
    for (const [idx, item] of cases.entries()) {
      const outDir = path.join(tmp, `must-not-exist-${idx}`);
      const res = spawnSync('bash', [script, ...item.args, '--out', outDir], {
        env: { PATH: process.env.PATH, ...item.env },
        encoding: 'utf8',
        timeout: 10_000,
      });
      assert.ifError(res.error);
      assert.equal(res.status, 1, res.stdout + res.stderr);
      assert.match(res.stderr, item.expect);
      assert.equal(fs.existsSync(outDir), false, 'must reject before creating output dir');
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

// Pure-JS TAR+GZIP builder helper for 100% offline deterministic installer tests
function buildTestTarGz(entries) {
  const blocks = [];
  for (const entry of entries) {
    const header = Buffer.alloc(512, 0);
    const name = entry.name;
    const typeFlag = entry.type || '0';
    const data = entry.data ? (Buffer.isBuffer(entry.data) ? entry.data : Buffer.from(entry.data, 'utf8')) : Buffer.alloc(0);
    const linkName = entry.linkName || '';
    const mode = entry.mode ?? (typeFlag === '5' ? 0o755 : 0o644);

    header.write(name.slice(0, 100), 0, 'utf8');
    header.write(`${mode.toString(8).padStart(7, '0')}\0`, 100, 'ascii');
    header.write('0000000\0', 108, 'ascii');
    header.write('0000000\0', 116, 'ascii');
    header.write(`${data.length.toString(8).padStart(11, '0')}\0`, 124, 'ascii');
    header.write(`${Math.floor(1735689600).toString(8).padStart(11, '0')}\0`, 136, 'ascii');
    header.fill(0x20, 148, 156);
    header.write(typeFlag, 156, 1, 'ascii');
    if (linkName) header.write(linkName.slice(0, 100), 157, 'utf8');
    header.write('ustar\0', 257, 'ascii');
    header.write('00', 263, 'ascii');

    let chksum = 0;
    for (let i = 0; i < 512; i += 1) chksum += header[i];
    header.write(`${chksum.toString(8).padStart(6, '0')}\0 `, 148, 'ascii');

    blocks.push(header);
    if (data.length > 0) {
      blocks.push(data);
      const rem = data.length % 512;
      if (rem !== 0) blocks.push(Buffer.alloc(512 - rem, 0));
    }
  }
  blocks.push(Buffer.alloc(1024, 0));
  return zlib.gzipSync(Buffer.concat(blocks));
}

function makeFakeResponse(status, body, contentType = 'application/json') {
  const buf = Buffer.isBuffer(body) ? body : Buffer.from(typeof body === 'string' ? body : JSON.stringify(body), 'utf8');
  return {
    ok: status >= 200 && status < 300,
    status,
    headers: new Map([
      ['content-type', contentType],
      ['content-length', String(buf.length)],
    ]),
    async json() {
      return JSON.parse(buf.toString('utf8'));
    },
    async arrayBuffer() {
      return buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength);
    },
    body: {
      async *[Symbol.asyncIterator]() {
        yield buf;
      },
    },
  };
}

test('ios-dsh-slot-installer validates SemVer, range matching, and non-iOS package skipping', async () => {
  const {
    isValidSemver,
    satisfiesRange,
    resolveBestVersion,
    shouldSkipIosPackage,
  } = await import('./ios-dsh-slot-installer.mjs');

  assert.equal(isValidSemver('0.3.0-rc.2'), true);
  assert.equal(isValidSemver('0.4.1'), true);
  assert.equal(isValidSemver('1.0.0-beta.1'), true);
  assert.equal(isValidSemver('v0.3.1'), false);
  assert.equal(isValidSemver('../0.3.1'), false);
  assert.equal(isValidSemver('0.3.1; rm -rf /'), false);
  assert.equal(isValidSemver('0.3.1-..'), false);
  assert.equal(isValidSemver(''), false);

  assert.equal(satisfiesRange('1.5.2', '^1.2.0'), true);
  assert.equal(satisfiesRange('2.0.0', '^1.2.0'), false);
  assert.equal(satisfiesRange('1.2.9', '~1.2.3'), true);
  assert.equal(satisfiesRange('1.3.0', '~1.2.3'), false);
  assert.equal(satisfiesRange('1.50.0', '>= 1.43.0 < 2'), true);
  assert.equal(satisfiesRange('2.0.0', '>= 1.43.0 < 2'), false);
  assert.equal(satisfiesRange('4.2.1', '4'), true);
  assert.equal(satisfiesRange('1.5.0', '1.2.0 - 1.6.0'), true);
  assert.equal(satisfiesRange('2.1.0', '^1.0.0 || ^2.0.0'), true);
  assert.equal(satisfiesRange('1.3.0-rc.1', '^1.2.0'), false);
  assert.equal(satisfiesRange('0.3.0-rc.2', '0.3.0-rc.2'), true);

  const pack = {
    versions: {
      '1.0.0': {},
      '1.2.0': {},
      '1.2.5': {},
      '1.3.0-rc.1': {},
      '2.0.0': {},
    },
  };
  assert.equal(resolveBestVersion(pack, '~1.2.0'), '1.2.5');
  assert.equal(resolveBestVersion(pack, '^1.0.0'), '1.2.5');
  assert.equal(resolveBestVersion(pack, '1.3.0-rc.1'), '1.3.0-rc.1');

  assert.equal(shouldSkipIosPackage('@deepseek-ai/libreoffice-kit-linux-arm64-glibc', null, { isOptional: true }), true);
  assert.equal(shouldSkipIosPackage('@deepseek-ai/libreoffice-kit-wasm', null, { isOptional: false }), true);
  assert.equal(shouldSkipIosPackage('@deepseek-ai/node-addon-system-darwin-arm64', null, { isOptional: true }), true);
  assert.equal(shouldSkipIosPackage('@img/sharp-darwin-arm64', null, { isOptional: true }), true);
  assert.equal(shouldSkipIosPackage('@img/colour', null, { isOptional: true }), true);
  assert.equal(shouldSkipIosPackage('@vscode/ripgrep-linux-arm64', null, { isOptional: true }), true);
  assert.equal(shouldSkipIosPackage('node-pty', null, { isOptional: false }), true);
  assert.equal(shouldSkipIosPackage('sherpa-onnx-darwin-arm64', null, { isOptional: true }), true);
  assert.equal(shouldSkipIosPackage('some-native-win32-x64', null, { isOptional: true }), true);
  assert.equal(shouldSkipIosPackage('custom-opt', { os: ['linux'] }, { isOptional: true }), true);
  assert.equal(shouldSkipIosPackage('@deepseek-ai/dsh', null, { isOptional: false }), false);
  assert.equal(shouldSkipIosPackage('js-yaml', null, { isOptional: false }), false);
});

test('ios-dsh-slot-installer resolves graph with fallback registry, nesting, SRI verification, and cleanup', async () => {
  const { installDshIntoSlot } = await import('./ios-dsh-slot-installer.mjs');
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-dsh-install-'));
  const stageDir = path.join(tmp, 'slot-b.stage');

  try {
    const tgzDsh = buildTestTarGz([
      {
        name: 'package/package.json',
        data: JSON.stringify({
          name: '@deepseek-ai/dsh',
          version: '0.3.1',
          dependencies: {
            'pure-dep': '^1.0.0',
            'nested-parent': '^1.0.0',
          },
          devDependencies: { 'should-never-fetch-dev': '^1.0.0' },
          optionalDependencies: {
            '@img/sharp-darwin-arm64': '^0.33.0',
            'sherpa-onnx-linux-arm64': '^1.0.0',
            'node-pty': '^1.0.0',
          },
        }),
      },
      { name: 'package/lib/bin.js', data: 'export async function runCli() { return "v0.3.1"; }\n' },
      { name: 'package/lib/bin.js.map', data: '{"mappings":"AAAA"}' },
      { name: 'package/lib/types.d.ts', data: 'export declare function runCli(): Promise<string>;' },
      { name: 'package/docs/guide.md', data: '# unused docs' },
      { name: 'package/skills/demo/SKILL.md', data: '# keep skill' },
    ]);

    const tgzPureV1 = buildTestTarGz([
      {
        name: 'package/package.json',
        data: JSON.stringify({
          name: 'pure-dep',
          version: '1.2.0',
          // Circular reference back to root should not loop infinitely
          dependencies: { '@deepseek-ai/dsh': '0.3.1' },
        }),
      },
      { name: 'package/index.js', data: 'module.exports = "pure-1.2.0";\n' },
      { name: 'package/native.node', data: 'fake-binary' },
    ]);

    const tgzPureV2 = buildTestTarGz([
      { name: 'package/package.json', data: JSON.stringify({ name: 'pure-dep', version: '2.0.0' }) },
      { name: 'package/index.js', data: 'module.exports = "pure-2.0.0";\n' },
    ]);

    const tgzNestedParent = buildTestTarGz([
      {
        name: 'package/package.json',
        data: JSON.stringify({
          name: 'nested-parent',
          version: '1.0.0',
          dependencies: { 'pure-dep': '^2.0.0' },
        }),
      },
      { name: 'package/index.js', data: 'module.exports = require("pure-dep");\n' },
    ]);

    const sri = (buf) => `sha512-${crypto.createHash('sha512').update(buf).digest('base64')}`;
    const sha1 = (buf) => crypto.createHash('sha1').update(buf).digest('hex');

    const reg1 = 'https://reg1.example.test';
    const reg2 = 'https://reg2.example.test';
    const fetchedUrls = [];

    const packuments = {
      '@deepseek-ai%2Fdsh': {
        versions: {
          '0.3.1': {
            name: '@deepseek-ai/dsh',
            version: '0.3.1',
            dependencies: { 'pure-dep': '^1.0.0', 'nested-parent': '^1.0.0' },
            devDependencies: { 'should-never-fetch-dev': '^1.0.0' },
            optionalDependencies: {
              '@img/sharp-darwin-arm64': '^0.33.0',
              'sherpa-onnx-linux-arm64': '^1.0.0',
              'node-pty': '^1.0.0',
            },
            dist: { tarball: `${reg2}/tarballs/dsh-0.3.1.tgz`, integrity: sri(tgzDsh) },
          },
        },
      },
      'pure-dep': {
        versions: {
          '1.2.0': {
            name: 'pure-dep',
            version: '1.2.0',
            dependencies: { '@deepseek-ai/dsh': '0.3.1' },
            dist: { tarball: `${reg2}/tarballs/pure-1.2.0.tgz`, shasum: sha1(tgzPureV1) },
          },
          '2.0.0': {
            name: 'pure-dep',
            version: '2.0.0',
            dist: { tarball: `${reg2}/tarballs/pure-2.0.0.tgz`, integrity: sri(tgzPureV2) },
          },
        },
      },
      'nested-parent': {
        versions: {
          '1.0.0': {
            name: 'nested-parent',
            version: '1.0.0',
            dependencies: { 'pure-dep': '^2.0.0' },
            dist: { tarball: `${reg2}/tarballs/nested-1.0.0.tgz`, integrity: sri(tgzNestedParent) },
          },
        },
      },
    };

    const tarballs = {
      '/tarballs/dsh-0.3.1.tgz': tgzDsh,
      '/tarballs/pure-1.2.0.tgz': tgzPureV1,
      '/tarballs/pure-2.0.0.tgz': tgzPureV2,
      '/tarballs/nested-1.0.0.tgz': tgzNestedParent,
    };

    const fetcher = async (url) => {
      fetchedUrls.push(url);
      if (url.startsWith(reg1)) {
        return makeFakeResponse(503, { error: 'mirror unavailable' });
      }
      const u = new URL(url);
      if (tarballs[u.pathname]) {
        return makeFakeResponse(200, tarballs[u.pathname], 'application/octet-stream');
      }
      const key = u.pathname.slice(1);
      if (packuments[key]) {
        return makeFakeResponse(200, packuments[key]);
      }
      return makeFakeResponse(404, { error: 'not found' });
    };

    const progressEvents = [];
    const result = await installDshIntoSlot({
      version: '0.3.1',
      stageDir,
      registries: [reg1, reg2],
      onProgress: (ev) => progressEvents.push(ev),
      fetcher,
    });

    assert.equal(result.ok, true);
    assert.equal(result.version, '0.3.1');
    assert.equal(result.registry, reg2);
    assert.ok(progressEvents.some((e) => e.phase === 'done' && e.percent === 100));

    // Confirm devDependencies and skipped optionalDependencies were never fetched
    assert.equal(fetchedUrls.some((u) => u.includes('should-never-fetch-dev')), false);
    assert.equal(fetchedUrls.some((u) => u.includes('sharp-darwin')), false);
    assert.equal(fetchedUrls.some((u) => u.includes('sherpa-onnx')), false);
    assert.equal(fetchedUrls.some((u) => u.includes('node-pty')), false);

    // Confirm hoisted & nested package placement
    const installedDshPkg = JSON.parse(
      fs.readFileSync(path.join(stageDir, 'node_modules', '@deepseek-ai', 'dsh', 'package.json'), 'utf8'),
    );
    assert.equal(installedDshPkg.version, '0.3.1');
    assert.equal(fs.existsSync(path.join(stageDir, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'bin.js')), true);
    assert.equal(fs.existsSync(path.join(stageDir, 'node_modules', '@deepseek-ai', 'dsh', 'skills', 'demo', 'SKILL.md')), true);

    // Confirm unused files were stripped
    assert.equal(fs.existsSync(path.join(stageDir, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'bin.js.map')), false);
    assert.equal(fs.existsSync(path.join(stageDir, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'types.d.ts')), false);
    assert.equal(fs.existsSync(path.join(stageDir, 'node_modules', '@deepseek-ai', 'dsh', 'docs', 'guide.md')), false);
    assert.equal(fs.existsSync(path.join(stageDir, 'node_modules', 'pure-dep', 'native.node')), false);

    const rootPurePkg = JSON.parse(fs.readFileSync(path.join(stageDir, 'node_modules', 'pure-dep', 'package.json'), 'utf8'));
    const nestedPurePkg = JSON.parse(
      fs.readFileSync(path.join(stageDir, 'node_modules', 'nested-parent', 'node_modules', 'pure-dep', 'package.json'), 'utf8'),
    );
    assert.equal(rootPurePkg.version, '1.2.0');
    assert.equal(nestedPurePkg.version, '2.0.0');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-dsh-slot-installer rejects tampered integrity, tar traversal/symlink escapes, and cleans up stageDir', async () => {
  const { installDshIntoSlot, extractTarGzSafe } = await import('./ios-dsh-slot-installer.mjs');
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-dsh-sec-'));

  try {
    // 1. Direct TAR traversal / absolute path / symlink / hardlink escape checks
    const badArchives = [
      { label: 'dotdot', entries: [{ name: 'package/../../evil.txt', data: 'pwn' }] },
      { label: 'absolute', entries: [{ name: '/etc/evil.txt', data: 'pwn' }] },
      { label: 'symlink-escape', entries: [{ name: 'package/link', type: '2', linkName: '../../../etc/passwd' }] },
      { label: 'symlink-abs', entries: [{ name: 'package/link', type: '2', linkName: '/etc/passwd' }] },
      { label: 'hardlink-escape', entries: [{ name: 'package/hl', type: '1', linkName: '../../etc/passwd' }] },
    ];
    for (const item of badArchives) {
      const target = path.join(tmp, `bad-${item.label}`);
      const tgz = buildTestTarGz(item.entries);
      await assert.rejects(
        () => extractTarGzSafe(tgz, target),
        /拒绝/,
        `must reject malicious archive: ${item.label}`,
      );
    }

    // 2. Integrity mismatch must abort and delete stageDir
    const stageBadSha = path.join(tmp, 'stage-bad-sha');
    const goodTgz = buildTestTarGz([
      { name: 'package/package.json', data: JSON.stringify({ name: '@deepseek-ai/dsh', version: '0.3.2' }) },
      { name: 'package/lib/bin.js', data: 'export {};\n' },
    ]);
    const badIntegrityFetcher = async (url) => {
      if (url.endsWith('.tgz')) {
        return makeFakeResponse(200, goodTgz, 'application/octet-stream');
      }
      return makeFakeResponse(200, {
        versions: {
          '0.3.2': {
            name: '@deepseek-ai/dsh',
            version: '0.3.2',
            dist: {
              tarball: 'https://reg.example.test/dsh-0.3.2.tgz',
              integrity: `sha512-${Buffer.alloc(64, 0xaa).toString('base64')}`,
            },
          },
        },
      });
    };
    await assert.rejects(
      () =>
        installDshIntoSlot({
          version: '0.3.2',
          stageDir: stageBadSha,
          registries: ['https://reg.example.test'],
          fetcher: badIntegrityFetcher,
        }),
      /完整性校验失败/,
    );
    assert.equal(fs.existsSync(stageBadSha), false, 'failed stageDir must be cleaned up');

    // 3. AbortSignal cancellation cleans up stageDir
    const stageAbort = path.join(tmp, 'stage-abort');
    const ac = new AbortController();
    const slowFetcher = async (_url, { signal }) => {
      await new Promise((resolve, reject) => {
        const t = setTimeout(resolve, 5_000);
        signal?.addEventListener(
          'abort',
          () => {
            clearTimeout(t);
            const e = new Error('aborted');
            e.name = 'AbortError';
            reject(e);
          },
          { once: true },
        );
      });
      return makeFakeResponse(200, {});
    };
    const pendingInstall = installDshIntoSlot({
      version: '0.3.3',
      stageDir: stageAbort,
      registries: ['https://reg.example.test'],
      signal: ac.signal,
      fetcher: slowFetcher,
    });
    setTimeout(() => ac.abort(), 40);
    await assert.rejects(() => pendingInstall, (err) => err?.name === 'AbortError');
    assert.equal(fs.existsSync(stageAbort), false, 'cancelled stageDir must be cleaned up');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-dsh-slot-installer enforces HTTPS/explicit-loopback policy for dist.tarball URLs', async () => {
  const { installDshIntoSlot } = await import('./ios-dsh-slot-installer.mjs');
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-dsh-https-'));

  try {
    const goodTgz = buildTestTarGz([
      { name: 'package/package.json', data: JSON.stringify({ name: '@deepseek-ai/dsh', version: '0.3.4' }) },
      { name: 'package/lib/bin.js', data: 'export {};\n' },
    ]);
    const integrity = `sha512-${crypto.createHash('sha512').update(goodTgz).digest('base64')}`;

    // 1. Reject plaintext non-loopback HTTP, illegal schemes, and mismatched-origin loopback HTTP
    const rejectedCases = [
      {
        label: 'plaintext-http',
        registries: ['https://reg.example.test'],
        tarball: 'http://evil.example.test/dsh-0.3.4.tgz',
      },
      {
        label: 'file-scheme',
        registries: ['https://reg.example.test'],
        tarball: 'file:///etc/passwd',
      },
      {
        label: 'ftp-scheme',
        registries: ['https://reg.example.test'],
        tarball: 'ftp://reg.example.test/dsh-0.3.4.tgz',
      },
      {
        label: 'loopback-not-configured',
        registries: ['https://reg.example.test'],
        tarball: 'http://127.0.0.1:9999/dsh-0.3.4.tgz',
      },
      {
        label: 'loopback-different-origin',
        registries: ['http://127.0.0.1:18080'],
        tarball: 'http://127.0.0.1:19999/dsh-0.3.4.tgz',
      },
    ];

    for (const item of rejectedCases) {
      const requested = [];
      const stageDir = path.join(tmp, `reject-${item.label}`);
      const fetcher = async (url) => {
        requested.push(url);
        return makeFakeResponse(200, {
          versions: {
            '0.3.4': {
              name: '@deepseek-ai/dsh',
              version: '0.3.4',
              dist: { tarball: item.tarball, integrity },
            },
          },
        });
      };

      await assert.rejects(
        () =>
          installDshIntoSlot({
            version: '0.3.4',
            stageDir,
            registries: item.registries,
            fetcher,
          }),
        /拒绝不安全的 dist\.tarball 下载地址/,
        `must reject tarball URL for case: ${item.label}`,
      );
      assert.equal(requested.includes(item.tarball), false, `must never fetch untrusted URL: ${item.tarball}`);
      assert.equal(fs.existsSync(stageDir), false, 'failed stageDir must be cleaned up');
    }

    // 2. Allow same-origin loopback HTTP when explicitly passed in registries
    for (const loopbackOrigin of ['http://127.0.0.1:18081', 'http://localhost:18082', 'http://[::1]:18083']) {
      const stageDir = path.join(tmp, `allow-${crypto.randomBytes(4).toString('hex')}`);
      const tarballUrl = `${loopbackOrigin}/tarballs/dsh-0.3.4.tgz`;
      const fetcher = async (url) => {
        if (url === tarballUrl) {
          return makeFakeResponse(200, goodTgz, 'application/octet-stream');
        }
        return makeFakeResponse(200, {
          versions: {
            '0.3.4': {
              name: '@deepseek-ai/dsh',
              version: '0.3.4',
              dist: { tarball: tarballUrl, integrity },
            },
          },
        });
      };
      const res = await installDshIntoSlot({
        version: '0.3.4',
        stageDir,
        registries: [loopbackOrigin],
        fetcher,
      });
      assert.equal(res.ok, true);
      assert.equal(res.registry, loopbackOrigin);
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-dsh-slot-installer caps packument response size via bounded buffer read instead of res.json()', async () => {
  const { installDshIntoSlot, DEFAULT_MAX_PACKUMENT_BYTES } = await import('./ios-dsh-slot-installer.mjs');
  assert.equal(DEFAULT_MAX_PACKUMENT_BYTES, 16 * 1024 * 1024);

  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-dsh-packcap-'));
  try {
    // 1. Reject when Content-Length header exceeds maxPackumentBytes
    const stageHeaderCap = path.join(tmp, 'stage-header-cap');
    const oversizedPayload = JSON.stringify({ versions: { '0.3.5': { pad: 'x'.repeat(2048) } } });
    await assert.rejects(
      () =>
        installDshIntoSlot({
          version: '0.3.5',
          stageDir: stageHeaderCap,
          registries: ['https://reg.example.test'],
          maxPackumentBytes: 512,
          fetcher: async () => {
            const res = makeFakeResponse(200, oversizedPayload);
            res.json = async () => {
              throw new Error('res.json() must not be invoked');
            };
            return res;
          },
        }),
      /超出安全上限/,
    );
    assert.equal(fs.existsSync(stageHeaderCap), false);

    // 2. Reject when streaming body exceeds maxPackumentBytes without Content-Length header
    const stageStreamCap = path.join(tmp, 'stage-stream-cap');
    await assert.rejects(
      () =>
        installDshIntoSlot({
          version: '0.3.5',
          stageDir: stageStreamCap,
          registries: ['https://reg.example.test'],
          maxPackumentBytes: 512,
          fetcher: async () => ({
            ok: true,
            status: 200,
            headers: new Map([['content-type', 'application/json']]),
            async json() {
              throw new Error('res.json() must not be invoked');
            },
            body: {
              async *[Symbol.asyncIterator]() {
                yield Buffer.from('{"versions":{"0.3.5":{"pad":"', 'utf8');
                yield Buffer.from('A'.repeat(600), 'utf8');
                yield Buffer.from('"}}}', 'utf8');
              },
            },
          }),
        }),
      /超出安全上限/,
    );
    assert.equal(fs.existsSync(stageStreamCap), false);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-dsh-slot-installer readTarNumber and extractTarGzSafe reject negative and overflowing GNU base-256 numbers', async () => {
  const { readTarNumber, extractTarGzSafe } = await import('./ios-dsh-slot-installer.mjs');

  // Valid positive base-256: 512
  const valid512 = Buffer.from([0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x02, 0x00]);
  assert.equal(readTarNumber(valid512, 0, 12), 512);

  // Exact Number.MAX_SAFE_INTEGER (0x001F_FFFF_FFFF_FFFF)
  const maxSafe = Buffer.from([0x80, 0, 0, 0, 0, 0x1f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]);
  assert.equal(readTarNumber(maxSafe, 0, 12), Number.MAX_SAFE_INTEGER);

  // Negative two's complement (0xFF... and 0xC0...)
  const negAllFf = Buffer.alloc(12, 0xff);
  assert.throws(() => readTarNumber(negAllFf, 0, 12), /拒绝 TAR 负数 base-256/);
  const negC0 = Buffer.from([0xc0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]);
  assert.throws(() => readTarNumber(negC0, 0, 12), /拒绝 TAR 负数 base-256/);

  // Overflow: Number.MAX_SAFE_INTEGER + 1 (0x0020_0000_0000_0000) and high non-zero byte (0x81...)
  const overflowOne = Buffer.from([0x80, 0, 0, 0, 0, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
  assert.throws(() => readTarNumber(overflowOne, 0, 12), /拒绝 TAR 溢出 base-256/);
  const overflowHigh = Buffer.from([0x81, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
  assert.throws(() => readTarNumber(overflowHigh, 0, 12), /拒绝 TAR 溢出 base-256/);

  // End-to-end TAR extraction with crafted base-256 size header
  const buildCraftedSizeTarGz = (sizeFieldBytes) => {
    const header = Buffer.alloc(512, 0);
    header.write('package/index.js', 0, 'utf8');
    header.write('0000644\0', 100, 'ascii');
    header.write('0000000\0', 108, 'ascii');
    header.write('0000000\0', 116, 'ascii');
    sizeFieldBytes.copy(header, 124);
    header.write(`${Math.floor(1735689600).toString(8).padStart(11, '0')}\0`, 136, 'ascii');
    header.fill(0x20, 148, 156);
    header.write('0', 156, 1, 'ascii');
    header.write('ustar\0', 257, 'ascii');
    header.write('00', 263, 'ascii');
    let chksum = 0;
    for (let i = 0; i < 512; i += 1) chksum += header[i];
    header.write(`${chksum.toString(8).padStart(6, '0')}\0 `, 148, 'ascii');
    return zlib.gzipSync(Buffer.concat([header, Buffer.alloc(1024, 0)]));
  };

  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-dsh-base256-'));
  try {
    await assert.rejects(
      () => extractTarGzSafe(buildCraftedSizeTarGz(negAllFf), path.join(tmp, 'neg')),
      /拒绝 TAR 负数 base-256/,
    );
    await assert.rejects(
      () => extractTarGzSafe(buildCraftedSizeTarGz(overflowOne), path.join(tmp, 'ovf')),
      /拒绝 TAR 溢出 base-256/,
    );
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-dsh-slot-installer deferredLinks replaces dangling symlinks and rejects non-regular hardlink sources', async () => {
  const { extractTarGzSafe } = await import('./ios-dsh-slot-installer.mjs');
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-dsh-links-'));

  try {
    // 1. Pre-existing dangling symlink at link target must be cleaned up via lstatSync (no EEXIST)
    const destDangling = path.join(tmp, 'dangling-replace');
    fs.mkdirSync(path.join(destDangling, 'bin'), { recursive: true });
    fs.symlinkSync('nonexistent-target.js', path.join(destDangling, 'bin', 'cli.js'));

    const tgzReplace = buildTestTarGz([
      { name: 'package/lib/real.js', data: 'console.log("ok");\n' },
      { name: 'package/bin/cli.js', type: '2', linkName: '../lib/real.js' },
      { name: 'package/bin/cli-hard.js', type: '1', linkName: 'package/lib/real.js' },
    ]);
    await extractTarGzSafe(tgzReplace, destDangling, { filterUnused: false });
    assert.equal(fs.readlinkSync(path.join(destDangling, 'bin', 'cli.js')), '../lib/real.js');
    assert.equal(
      fs.lstatSync(path.join(destDangling, 'bin', 'cli-hard.js')).ino,
      fs.lstatSync(path.join(destDangling, 'lib', 'real.js')).ino,
    );

    // 2. Hardlink targeting a directory must be rejected
    const destHardDir = path.join(tmp, 'hard-to-dir');
    const tgzHardDir = buildTestTarGz([
      { name: 'package/sub/', type: '5' },
      { name: 'package/hl-dir', type: '1', linkName: 'package/sub' },
    ]);
    await assert.rejects(
      () => extractTarGzSafe(tgzHardDir, destHardDir, { filterUnused: false }),
      /拒绝硬链接指向非常规文件目标/,
    );

    // 3. Hardlink targeting a symlink (even pointing to a regular file) must be rejected
    const destHardSym = path.join(tmp, 'hard-to-sym');
    const tgzHardSym = buildTestTarGz([
      { name: 'package/real.js', data: 'export const x = 1;\n' },
      { name: 'package/sym.js', type: '2', linkName: 'real.js' },
      { name: 'package/hl-sym.js', type: '1', linkName: 'package/sym.js' },
    ]);
    await assert.rejects(
      () => extractTarGzSafe(tgzHardSym, destHardSym, { filterUnused: false }),
      /拒绝硬链接指向非常规文件目标/,
    );
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-node-supervisor resolveWorkerResourceLimits enforces safe bounds and RAM scaling', async () => {
  const { resolveWorkerResourceLimits } = await import('./ios-node-supervisor.mjs');
  const GiB = 1024 * 1024 * 1024;

  // Dynamic RAM defaults
  assert.deepEqual(resolveWorkerResourceLimits({ env: {}, totalMemBytes: 3 * GiB }), {
    maxOldGenerationSizeMb: 256,
    maxYoungGenerationSizeMb: 32,
  });
  assert.deepEqual(resolveWorkerResourceLimits({ env: {}, totalMemBytes: 4 * GiB }), {
    maxOldGenerationSizeMb: 320,
    maxYoungGenerationSizeMb: 32,
  });
  assert.deepEqual(resolveWorkerResourceLimits({ env: {}, totalMemBytes: 8 * GiB }), {
    maxOldGenerationSizeMb: 384,
    maxYoungGenerationSizeMb: 32,
  });

  // Environment override clamping [192, 512] and [16, 64]
  assert.deepEqual(
    resolveWorkerResourceLimits({
      env: { GB_IOS_WORKER_MAX_OLD_MB: '64', GB_IOS_WORKER_MAX_YOUNG_MB: '4' },
      totalMemBytes: 8 * GiB,
    }),
    { maxOldGenerationSizeMb: 192, maxYoungGenerationSizeMb: 16 },
  );
  assert.deepEqual(
    resolveWorkerResourceLimits({
      env: { GB_IOS_WORKER_MAX_OLD_MB: '2048', GB_IOS_WORKER_MAX_YOUNG_MB: '256' },
      totalMemBytes: 8 * GiB,
    }),
    { maxOldGenerationSizeMb: 512, maxYoungGenerationSizeMb: 64 },
  );
  assert.deepEqual(
    resolveWorkerResourceLimits({
      env: { GB_IOS_WORKER_MAX_OLD_MB: '448' },
      totalMemBytes: 8 * GiB,
    }),
    { maxOldGenerationSizeMb: 448, maxYoungGenerationSizeMb: 32 },
  );
});

test('ios-node-supervisor handles /v1/worker/install-dsh concurrency, cancel, and /v1/worker/gc', async () => {
  const { createSupervisorServer } = await import('./ios-node-supervisor.mjs');
  const token = 'supervisor-install-gc-test-token';
  const postedToWorker = [];
  const emittedEvents = [];

  let releaseFirstInstall = null;
  const fakeInstallDsh = async ({ version, stageDir, signal, onProgress }) => {
    onProgress?.({ phase: 'resolve', percent: 25, message: `Resolving ${version}` });
    await new Promise((resolve, reject) => {
      releaseFirstInstall = resolve;
      signal?.addEventListener(
        'abort',
        () => {
          const e = new Error('cancelled');
          e.name = 'AbortError';
          reject(e);
        },
        { once: true },
      );
    });
    onProgress?.({ phase: 'done', percent: 100, message: 'done' });
    return { ok: true, version, stageDir, packageCount: 3 };
  };

  const server = createSupervisorServer(token, {
    installDsh: fakeInstallDsh,
    onEvent: (type, data) => emittedEvents.push({ type, data }),
    getActiveWorker: () => ({
      postMessage(msg) {
        postedToWorker.push(msg);
      },
    }),
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));

  try {
    const { port } = server.address();
    const base = `http://127.0.0.1:${port}`;
    const authHeaders = {
      authorization: `Bearer ${token}`,
      'content-type': 'application/json',
    };

    // 1. Unauthorized /v1/worker/gc must return 401
    const unauthGc = await fetch(`${base}/v1/worker/gc`, { method: 'POST', body: '{}' });
    assert.equal(unauthGc.status, 401);

    // 2. Authorized /v1/worker/gc notifies active worker and returns memoryUsage
    const gcRes = await fetch(`${base}/v1/worker/gc`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ reason: 'thermal_critical' }),
    });
    assert.equal(gcRes.status, 200);
    const gcBody = await gcRes.json();
    assert.equal(gcBody.ok, true);
    assert.equal(gcBody.workerNotified, true);
    assert.ok(gcBody.memoryUsage && typeof gcBody.memoryUsage.rss === 'number');
    assert.deepEqual(postedToWorker, [{ type: 'gc', reason: 'thermal_critical' }]);

    // 3. Start install #1 -> concurrent install #2 must be rejected with 409 -> cancel aborts #1 cleanly
    const install1Promise = fetch(`${base}/v1/worker/install-dsh`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ version: '0.3.5', stageDir: '/tmp/stage-1' }),
    });
    await new Promise((r) => setTimeout(r, 40));

    const install2Res = await fetch(`${base}/v1/worker/install-dsh`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ version: '0.3.5', stageDir: '/tmp/stage-2' }),
    });
    assert.equal(install2Res.status, 409);
    const install2Body = await install2Res.json();
    assert.equal(install2Body.error, 'install_in_progress');

    const cancelRes = await fetch(`${base}/v1/worker/install-dsh/cancel`, {
      method: 'POST',
      headers: authHeaders,
      body: '{}',
    });
    assert.equal(cancelRes.status, 200);
    const cancelBody = await cancelRes.json();
    assert.equal(cancelBody.cancelled, true);

    const install1Res = await install1Promise;
    const install1Body = await install1Res.json();
    assert.equal(install1Body.ok, false);
    assert.equal(install1Body.cancelled, true);

    // 4. Subsequent install after cancellation succeeds cleanly and emits progress events
    const install3Promise = fetch(`${base}/v1/worker/install-dsh`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ version: '0.3.6', stageDir: '/tmp/stage-3' }),
    });
    await new Promise((r) => setTimeout(r, 40));
    releaseFirstInstall?.();
    const install3Res = await install3Promise;
    assert.equal(install3Res.status, 200);
    const install3Body = await install3Res.json();
    assert.equal(install3Body.ok, true);
    assert.equal(install3Body.version, '0.3.6');
    assert.ok(emittedEvents.some((e) => e.type === 'upgrade_progress' && e.data.version === '0.3.6'));

    // 5. /v1/worker/thermal enforces auth, validates level, clamps, and notifies worker
    const unauthThermal = await fetch(`${base}/v1/worker/thermal`, { method: 'POST', body: '{}' });
    assert.equal(unauthThermal.status, 401);

    const badThermal = await fetch(`${base}/v1/worker/thermal`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ level: 'not-a-number' }),
    });
    assert.equal(badThermal.status, 400);

    const thermalRes = await fetch(`${base}/v1/worker/thermal`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ level: 5 }),
    });
    assert.equal(thermalRes.status, 200);
    const thermalBody = await thermalRes.json();
    assert.deepEqual(thermalBody, { ok: true, level: 3, throttled: true, workerNotified: true });
    assert.deepEqual(postedToWorker.at(-1), { type: 'thermal', level: 3 });
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
});

test('ios-path-map buildGuestEnvironment strips supervisor and gbridge secrets', async () => {
  const { buildGuestEnvironment } = await import(`./ios-path-map.mjs?strip=${Date.now()}`);
  const prevRpcPort = process.env.IOS_NATIVE_RPC_PORT;
  const prevRpcTok = process.env.IOS_NATIVE_RPC_TOKEN;
  try {
    process.env.IOS_NATIVE_RPC_PORT = '14444';
    process.env.IOS_NATIVE_RPC_TOKEN = 'rpc-keep-tok';
    const guest = buildGuestEnvironment({
      GBRIDGE_TOKEN: 'secret-gbridge',
      GBRIDGE_LAN_TOKEN: 'secret-gbridge-lan',
      GRASSBAG_IOS_SUPERVISOR_PORT: '18888',
      GRASSBAG_IOS_SUPERVISOR_TOKEN: 'secret-supervisor',
      NODE_OPTIONS: '--inspect',
      DYLD_INSERT_LIBRARIES: '/tmp/evil.dylib',
      SAFE_KEY: 'hello',
    });
    assert.equal(guest.GBRIDGE_TOKEN, undefined);
    assert.equal(guest.GBRIDGE_LAN_TOKEN, undefined);
    assert.equal(guest.GRASSBAG_IOS_SUPERVISOR_PORT, undefined);
    assert.equal(guest.GRASSBAG_IOS_SUPERVISOR_TOKEN, undefined);
    assert.equal(guest.NODE_OPTIONS, undefined);
    assert.equal(guest.DYLD_INSERT_LIBRARIES, undefined);
    assert.equal(guest.SAFE_KEY, 'hello');
    assert.equal(guest.IOS_NATIVE_RPC_PORT, '14444');
    assert.equal(guest.IOS_NATIVE_RPC_TOKEN, 'rpc-keep-tok');
  } finally {
    if (prevRpcPort === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevRpcPort;
    if (prevRpcTok === undefined) delete process.env.IOS_NATIVE_RPC_TOKEN;
    else process.env.IOS_NATIVE_RPC_TOKEN = prevRpcTok;
  }
});

test('ios-node-supervisor real Worker supports --expose-gc ack and initial/dynamic thermal throttling', async () => {
  const { createSupervisorServer } = await import('./ios-node-supervisor.mjs');
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-real-worker-'));
  const engineDir = path.join(tmp, 'engine');
  const homeDir = path.join(tmp, 'home');
  const dshHome = path.join(homeDir, '.dsh');
  const workspaceDir = path.join(homeDir, 'workspace');
  const stateFile = path.join(tmp, 'worker-state.json');
  fs.mkdirSync(path.join(engineDir, 'node_modules', '@deepseek-ai', 'dsh', 'lib'), { recursive: true });
  fs.mkdirSync(workspaceDir, { recursive: true });

  const shimPath = path.join(shimsDir, 'ios-shim.mjs');
  fs.writeFileSync(
    path.join(engineDir, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'bin.js'),
    `
      import fs from 'node:fs';
      import { parentPort } from 'node:worker_threads';
      import { pathToFileURL } from 'node:url';
      const shim = await import(pathToFileURL(${JSON.stringify(shimPath)}).href);
      const stateFile = ${JSON.stringify(stateFile)};
      const writeState = () => {
        fs.writeFileSync(stateFile, JSON.stringify({
          hasGc: typeof globalThis.gc === 'function',
          initialThermalEnv: process.env.GB_IOS_THERMAL_THROTTLE,
          maxConcurrent: shim.getIshMaxConcurrency(),
        }), 'utf8');
      };
      export async function runCli() {
        writeState();
        parentPort?.on('message', (msg) => {
          if (msg?.type === 'thermal') {
            setTimeout(writeState, 20);
          }
        });
        setInterval(() => {}, 1000);
      }
    `,
    'utf8',
  );

  const token = 'real-worker-e2e-token';
  const server = createSupervisorServer(token, { onEvent: () => {} });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const base = `http://127.0.0.1:${port}`;
  const headers = { authorization: `Bearer ${token}`, 'content-type': 'application/json' };

  const waitForState = async (predicate, timeoutMs = 4000) => {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      if (fs.existsSync(stateFile)) {
        try {
          const obj = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
          if (predicate(obj)) return obj;
        } catch {}
      }
      await new Promise((r) => setTimeout(r, 40));
    }
    throw new Error('Timed out waiting for worker state');
  };

  try {
    const startRes = await fetch(`${base}/v1/worker/start`, {
      method: 'POST',
      headers,
      body: JSON.stringify({
        engineDir,
        homeDir,
        dshHome,
        workspaceDir,
        bridgeToken: 'test-bridge-tok',
        thermalReliefLevel: 2,
      }),
    });
    assert.equal(startRes.status, 200);

    const bootState = await waitForState((s) => s.hasGc === true);
    assert.equal(bootState.hasGc, true, 'DSH Worker must have --expose-gc');
    assert.equal(bootState.initialThermalEnv, '1', 'initial thermalReliefLevel=2 must set GB_IOS_THERMAL_THROTTLE=1');
    assert.equal(bootState.maxConcurrent, 1, 'initial maxConcurrent must be 1 when thermalReliefLevel=2');

    // GC must actually run and ack back
    const gcRes = await fetch(`${base}/v1/worker/gc`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ reason: 'e2e_test' }),
    });
    assert.equal(gcRes.status, 200);
    const gcBody = await gcRes.json();
    assert.equal(gcBody.workerNotified, true);
    assert.equal(gcBody.workerGcAcked, true);
    assert.equal(gcBody.workerGcInvoked, true);
    assert.ok(gcBody.workerMemoryUsage && typeof gcBody.workerMemoryUsage.heapUsed === 'number');

    // Cool down -> level 0 restores maxConcurrent to 2
    const coolRes = await fetch(`${base}/v1/worker/thermal`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ level: 0 }),
    });
    assert.equal(coolRes.status, 200);
    const coolState = await waitForState((s) => s.maxConcurrent === 2);
    assert.equal(coolState.maxConcurrent, 2);

    // Heat up -> level 3 throttles maxConcurrent back to 1
    await fetch(`${base}/v1/worker/thermal`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ level: 3 }),
    });
    const hotState = await waitForState((s) => s.maxConcurrent === 1);
    assert.equal(hotState.maxConcurrent, 1);
  } finally {
    await fetch(`${base}/v1/worker/stop`, { method: 'POST', headers, body: '{}' }).catch(() => {});
    await new Promise((resolve) => server.close(resolve));
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('IosRuntimeController.swift wires thermal forwarding, fullWebUi restart, and stopEngineSync resets', () => {
  const swiftSrc = fs.readFileSync(
    path.join(repoRoot, 'app', 'ios', 'LocalPackages', 'GrassBagIosContainer', 'Sources', 'IosRuntimeController.swift'),
    'utf8',
  );
  assert.match(swiftSrc, /path:\s*"\/v1\/worker\/thermal"/);
  assert.match(swiftSrc, /"thermalReliefLevel":\s*thermalLevel/);
  assert.match(swiftSrc, /"fullWebUi":\s*fullWebUi/);
  assert.match(swiftSrc, /private var localWebUiEnabled:\s*Bool\s*=\s*false/);
  assert.match(swiftSrc, /self\.localWebUiEnabled\s*=\s*true/);
  assert.match(swiftSrc, /dshWebUrl\s*=\s*""/);
  assert.match(swiftSrc, /bridgePort\s*=\s*13180/);
});

test('ios-shim.mjs createIshChildProcess fails fast with Chinese message when iSH is disabled while preserving native rg', async () => {
  let rpcHits = 0;
  const server = http.createServer((req, res) => {
    rpcHits += 1;
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: true }));
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-shim-noish-'));
  fs.writeFileSync(path.join(tmp, 'note.txt'), 'alpha\nbeta match\ngamma\n', 'utf8');

  const shimUrl = new URL('./ios-shim.mjs', import.meta.url).href;
  const probeScript = `
    import assert from 'node:assert/strict';
    import childProcess from 'node:child_process';
    import {
      IOS_ISH_DISABLED_MESSAGE,
      createIshChildProcess,
      getIshConcurrencyState,
      isIshDisabled,
    } from ${JSON.stringify(shimUrl)};

    const expectedMsg = '当前版本为轻量化模式（已默认关闭 iSH），如需终端命令请连接远程主机';
    assert.equal(IOS_ISH_DISABLED_MESSAGE, expectedMsg);
    assert.equal(isIshDisabled({ GRASSBAG_IOS_ISH_AVAILABLE: '0' }), true);
    assert.equal(isIshDisabled({ GRASSBAG_IOS_EXECUTOR_MODE: 'nodemobile-only' }), true);
    assert.equal(isIshDisabled({ GRASSBAG_IOS_ISH_AVAILABLE: '1' }), false);

    const runChild = (child) => new Promise((resolve) => {
      const out = [];
      const err = [];
      let errors = 0;
      child.stdout.on('data', (c) => out.push(c));
      child.stderr.on('data', (c) => err.push(c));
      child.on('error', () => { errors += 1; });
      child.once('close', (code, signal) => {
        resolve({
          code,
          signal,
          errors,
          stdout: Buffer.concat(out).toString('utf8'),
          stderr: Buffer.concat(err).toString('utf8'),
        });
      });
    });

    // 1. GRASSBAG_IOS_ISH_AVAILABLE=0 with stripped RPC env vars (inline node script scenario)
    const stripped = await runChild(
      createIshChildProcess(['/bin/sh', '-c', 'echo nope'], {
        env: { GRASSBAG_IOS_ISH_AVAILABLE: '0', IOS_NATIVE_RPC_PORT: '', IOS_NATIVE_RPC_TOKEN: '' },
      }),
    );
    assert.equal(stripped.code, 127);
    assert.equal(stripped.signal, null);
    assert.equal(stripped.errors, 0);
    assert.equal(stripped.stderr.trim(), expectedMsg);
    assert.deepEqual(getIshConcurrencyState(), { active: 0, queued: 0, maxConcurrent: getIshConcurrencyState().maxConcurrent });

    // 2. GRASSBAG_IOS_EXECUTOR_MODE=nodemobile-only via patched child_process.spawn
    const modeOnly = await runChild(
      childProcess.spawn('/bin/sh', ['-c', 'uname'], {
        env: { GRASSBAG_IOS_ISH_AVAILABLE: '1', GRASSBAG_IOS_EXECUTOR_MODE: 'nodemobile-only' },
      }),
    );
    assert.equal(modeOnly.code, 127);
    assert.equal(modeOnly.stderr.trim(), expectedMsg);

    // 3. Native rg fast path still works when iSH is disabled
    const rg = await runChild(
      childProcess.spawn('rg', ['-n', 'match', 'note.txt'], { cwd: ${JSON.stringify(tmp)} }),
    );
    assert.equal(rg.code, 0);
    assert.equal(rg.stdout.trim(), '2:beta match');
    assert.equal(rg.stderr, '');
    console.log('IOS_SHIM_NO_ISH_OK');
  `;

  try {
    const res = spawnSync(process.execPath, ['--input-type=module', '-e', probeScript], {
      encoding: 'utf8',
      env: {
        ...process.env,
        GRASSBAG_IOS_ISH_AVAILABLE: '0',
        GRASSBAG_IOS_EXECUTOR_MODE: 'nodemobile-only',
        IOS_NATIVE_RPC_PORT: String(port),
        IOS_NATIVE_RPC_TOKEN: 'test-token',
      },
      timeout: 5000,
    });
    assert.equal(res.status, 0, `probe failed:\nstdout=${res.stdout}\nstderr=${res.stderr}`);
    assert.match(res.stdout, /IOS_SHIM_NO_ISH_OK/);
    assert.equal(rpcHits, 0, 'must not make any /v1/ish/exec-stream RPC calls when iSH is disabled');
  } finally {
    await new Promise((resolve) => server.close(resolve));
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
