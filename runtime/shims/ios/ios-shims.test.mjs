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
