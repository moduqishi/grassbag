import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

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
