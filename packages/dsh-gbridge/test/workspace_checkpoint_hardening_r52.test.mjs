import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { createGbridgeCore } from '../lib/index.js';
import {
  isValidCheckpointId,
  readCheckpointsManifest,
  writeCheckpointsManifest,
} from '../lib/domains/workspace.js';

function makeMockRes() {
  return {
    statusCode: 200,
    headers: {},
    bodyText: '',
    writableEnded: false,
    destroyed: false,
    setHeader(k, v) {
      this.headers[k.toLowerCase()] = v;
    },
    writeHead(status, hdrs = {}) {
      this.statusCode = status;
      for (const [k, v] of Object.entries(hdrs)) {
        this.headers[k.toLowerCase()] = v;
      }
    },
    end(chunk = '') {
      this.bodyText += typeof chunk === 'string' ? chunk : Buffer.from(chunk).toString('utf8');
      this.writableEnded = true;
    },
    json() {
      return JSON.parse(this.bodyText || '{}');
    },
  };
}

async function invokeCoreHttp(core, method, path, { body, token = 'r52-tok' } = {}) {
  const payload = body !== undefined ? Buffer.from(JSON.stringify(body), 'utf8') : Buffer.alloc(0);
  const req = Object.assign(Readable.from(payload.length > 0 ? [payload] : []), {
    method,
    url: `/gbridge/v1${path}`,
    headers: {
      host: '127.0.0.1:3081',
      authorization: `Bearer ${token}`,
      ...(body !== undefined ? { 'content-type': 'application/json', 'content-length': String(payload.length) } : {}),
    },
    socket: { remoteAddress: '127.0.0.1' },
  });
  const res = makeMockRes();
  await core.handleHttp(req, res, { mode: 'lan', bearerToken: token, lanPort: 3081 });
  return res;
}

function runGit(cwd, args) {
  return execFileSync('git', args, {
    cwd,
    encoding: 'utf8',
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: 'Test User',
      GIT_AUTHOR_EMAIL: 'test@example.com',
      GIT_COMMITTER_NAME: 'Test User',
      GIT_COMMITTER_EMAIL: 'test@example.com',
    },
  }).trim();
}

function gitRefExists(cwd, refName) {
  try {
    runGit(cwd, ['show-ref', '--verify', '--quiet', refName]);
    return true;
  } catch {
    return false;
  }
}

function tryCreateFifo(fifoPath) {
  if (process.platform === 'win32') return false;
  try {
    execFileSync('mkfifo', [fifoPath], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

function makeCheckpointHarness(t) {
  const root = mkdtempSync(join(tmpdir(), 'gb-r52-a3-ckpt-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-r52-a3-home-'));
  t.after(() => {
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  });
  const rawWsDir = join(root, 'ws');
  const rawOutsideDir = join(root, 'outside');
  mkdirSync(rawWsDir, { recursive: true });
  mkdirSync(rawOutsideDir, { recursive: true });
  const wsDir = realpathSync(rawWsDir);
  const outsideDir = realpathSync(rawOutsideDir);

  runGit(wsDir, ['init', '-b', 'main']);
  writeFileSync(join(wsDir, 'app.txt'), 'v1\n', 'utf8');
  runGit(wsDir, ['add', 'app.txt']);
  runGit(wsDir, ['commit', '-m', 'init']);

  const headSha = runGit(wsDir, ['rev-parse', 'HEAD']);
  const gitMetaDir = join(wsDir, '.git');
  const ownerPeer = { principal: { kind: 'owner' } };
  const ctx = {
    get(key) {
      if (key === 'workspaceRegistry') {
        return {
          list: () => [{ id: 'ws-r52', path: wsDir, title: 'R52CkptWs', sessionIds: [] }],
          archivedSessionIds: [],
          pinnedSessionIds: [],
        };
      }
      if (key === 'connection') {
        return { browserPeer: ownerPeer };
      }
      return undefined;
    },
  };
  const core = createGbridgeCore(ctx, { dshHome, token: 'r52-tok' });
  t.after(() => {
    core.dispose?.();
  });
  return { root: realpathSync(root), wsDir, outsideDir, gitMetaDir, headSha, core };
}

test('R52-A3: isValidCheckpointId enforces strict allowlist and rejects git ref injection patterns', () => {
  assert.equal(isValidCheckpointId('ckpt-m12ab-c3d4e5'), true);
  assert.equal(isValidCheckpointId('A'), true);
  assert.equal(isValidCheckpointId('a'.repeat(128)), true);
  assert.equal(isValidCheckpointId('ckpt_1.2-ok'), true);

  const invalid = [
    '',
    ' ',
    null,
    undefined,
    123,
    {},
    'a'.repeat(129),
    '-flag',
    '--stdin',
    '.hidden',
    '..',
    'a..b',
    '../heads/main',
    '../../heads/main',
    'foo/bar',
    'foo\\bar',
    'ckpt-1.lock',
    'ckpt-1.LOCK',
    'ckpt-1.',
    ' ckpt-1',
    'ckpt-1 ',
    'ckpt 1',
    'ckpt\n1',
    'ckpt\r1',
    'ckpt\t1',
    'ckpt\x001',
    'ckpt\x1f1',
    'ckpt@{0}',
    'ckpt~1',
    'ckpt^1',
    'ckpt:1',
  ];
  for (const id of invalid) {
    assert.equal(isValidCheckpointId(id), false, `expected invalid checkpointId: ${JSON.stringify(id)}`);
  }
});

test('R52-A3: DELETE, GET diff, and POST restore reject invalid checkpointId with 400 and never delete git refs', async (t) => {
  const { wsDir, headSha, core } = makeCheckpointHarness(t);

  // Plant git refs that an attacker might try to delete via ref injection
  runGit(wsDir, ['update-ref', 'refs/heads/protected-branch', headSha]);
  runGit(wsDir, ['update-ref', 'refs/grassbag/checkpoints/sub/nested', headSha]);

  const invalidIds = [
    '../../heads/main',
    '../../heads/protected-branch',
    'sub/nested',
    '../escape',
    'a..b',
    'ckpt-1.lock',
    'ckpt-1.LOCK',
    'ckpt-1.',
    '-d',
    '--stdin',
    ' ckpt-1',
    'ckpt-1 ',
    'ckpt 1',
    'ckpt\n1',
    'ckpt\r1',
    'ckpt\x001',
    'a'.repeat(129),
  ];

  for (const badId of invalidIds) {
    const encoded = encodeURIComponent(badId);

    const delRes = await invokeCoreHttp(core, 'DELETE', `/workspaces/ws-r52/checkpoints/${encoded}`);
    assert.equal(delRes.statusCode, 400, `DELETE ${JSON.stringify(badId)} expected 400, got ${delRes.statusCode}: ${delRes.bodyText}`);
    assert.equal(delRes.json().error?.code, 'gbridge/validation_error');

    const diffRes = await invokeCoreHttp(core, 'GET', `/workspaces/ws-r52/checkpoints/${encoded}/diff`);
    assert.equal(diffRes.statusCode, 400, `GET diff ${JSON.stringify(badId)} expected 400, got ${diffRes.statusCode}: ${diffRes.bodyText}`);
    assert.equal(diffRes.json().error?.code, 'gbridge/validation_error');

    const restoreByIdRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r52/checkpoints/restore', {
      body: { id: badId, skipAutoBackup: true },
    });
    assert.equal(restoreByIdRes.statusCode, 400, `POST restore(id) ${JSON.stringify(badId)} expected 400, got ${restoreByIdRes.statusCode}: ${restoreByIdRes.bodyText}`);
    assert.equal(restoreByIdRes.json().error?.code, 'gbridge/validation_error');

    const restoreByCkptIdRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r52/checkpoints/restore', {
      body: { checkpointId: badId, skipAutoBackup: true },
    });
    assert.equal(restoreByCkptIdRes.statusCode, 400, `POST restore(checkpointId) ${JSON.stringify(badId)} expected 400, got ${restoreByCkptIdRes.statusCode}: ${restoreByCkptIdRes.bodyText}`);
    assert.equal(restoreByCkptIdRes.json().error?.code, 'gbridge/validation_error');
  }

  // Empty / whitespace-only restore payloads also fail with 400 validation_error
  for (const body of [{}, { id: '' }, { id: '   ' }, { checkpointId: '' }]) {
    const res = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r52/checkpoints/restore', { body });
    assert.equal(res.statusCode, 400);
    assert.equal(res.json().error?.code, 'gbridge/validation_error');
  }

  // All git refs remain completely untouched
  assert.equal(gitRefExists(wsDir, 'refs/heads/main'), true);
  assert.equal(gitRefExists(wsDir, 'refs/heads/protected-branch'), true);
  assert.equal(gitRefExists(wsDir, 'refs/grassbag/checkpoints/sub/nested'), true);
});

test('R52-A3: DELETE skips git update-ref for unmanifested checkpointId while preserving full create/diff/restore/delete lifecycle', async (t) => {
  const { wsDir, gitMetaDir, headSha, core } = makeCheckpointHarness(t);

  // External ref with valid checkpointId format that is NOT present in the manifest
  const externalId = 'ckpt-external-unlisted-01';
  const externalRef = `refs/grassbag/checkpoints/${externalId}`;
  runGit(wsDir, ['update-ref', externalRef, headSha]);
  assert.equal(gitRefExists(wsDir, externalRef), true);

  const missingDelRes = await invokeCoreHttp(core, 'DELETE', `/workspaces/ws-r52/checkpoints/${externalId}`);
  assert.equal(missingDelRes.statusCode, 200, `DELETE unlisted expected 200, got ${missingDelRes.statusCode}: ${missingDelRes.bodyText}`);
  assert.equal(missingDelRes.json().deleted, false);
  assert.equal(gitRefExists(wsDir, externalRef), true, 'unlisted external git ref must NOT be deleted');
  assert.equal(existsSync(join(gitMetaDir, 'grassbag-checkpoints.json')), false, 'unlisted DELETE must not create manifest');

  // Create a real checkpoint
  const createRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r52/checkpoints', {
    body: { label: 'r52-lifecycle' },
  });
  assert.equal(createRes.statusCode, 201, `create failed: ${createRes.bodyText}`);
  const ckptId = createRes.json().checkpoint.id;
  assert.equal(isValidCheckpointId(ckptId), true);
  assert.equal(gitRefExists(wsDir, `refs/grassbag/checkpoints/${ckptId}`), true);

  // Mutate file -> diff -> restore
  writeFileSync(join(wsDir, 'app.txt'), 'v2-changed\n', 'utf8');
  const diffRes = await invokeCoreHttp(core, 'GET', `/workspaces/ws-r52/checkpoints/${ckptId}/diff`);
  assert.equal(diffRes.statusCode, 200, `diff failed: ${diffRes.bodyText}`);
  assert.equal(diffRes.json().files.length, 1);
  assert.match(diffRes.json().diff, /\+v2-changed/);

  const restoreRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r52/checkpoints/restore', {
    body: { id: ckptId, skipAutoBackup: true },
  });
  assert.equal(restoreRes.statusCode, 200, `restore failed: ${restoreRes.bodyText}`);
  assert.equal(restoreRes.json().restored, true);
  assert.equal(readFileSync(join(wsDir, 'app.txt'), 'utf8'), 'v1\n');

  // Delete the real checkpoint -> removes manifest entry and its git ref, but keeps external ref intact
  const delRes = await invokeCoreHttp(core, 'DELETE', `/workspaces/ws-r52/checkpoints/${ckptId}`);
  assert.equal(delRes.statusCode, 200, `delete failed: ${delRes.bodyText}`);
  assert.equal(delRes.json().deleted, true);
  assert.equal(gitRefExists(wsDir, `refs/grassbag/checkpoints/${ckptId}`), false);
  assert.equal(gitRefExists(wsDir, externalRef), true, 'external git ref must still remain untouched');

  const listRes = await invokeCoreHttp(core, 'GET', '/workspaces/ws-r52/checkpoints');
  assert.equal(listRes.statusCode, 200);
  assert.deepEqual(listRes.json().checkpoints, []);
});

test('R52-A3: checkpoints manifest rejects symlinks, dangling symlinks, dirs, FIFOs, oversized files, and writes atomically with 0o600 mode', async (t) => {
  const { outsideDir, gitMetaDir, core } = makeCheckpointHarness(t);
  const manifestPath = join(gitMetaDir, 'grassbag-checkpoints.json');
  const outsideFile = join(outsideDir, 'outside-secret.json');
  const outsideOrig = JSON.stringify({ v: 1, checkpoints: [{ id: 'leaked-from-outside', treeSha: 'deadbeef' }] });
  writeFileSync(outsideFile, outsideOrig, 'utf8');

  // Missing manifest returns empty array
  assert.deepEqual(await readCheckpointsManifest(gitMetaDir), []);

  // 1. Symlink pointing to outside file: read and write both refuse without touching target or leaving tmp files
  symlinkSync(outsideFile, manifestPath);
  await assert.rejects(
    () => readCheckpointsManifest(gitMetaDir),
    (err) => err?.status === 403 && err?.code === 'gbridge/symlink_not_allowed',
  );
  await assert.rejects(
    () => writeCheckpointsManifest(gitMetaDir, [{ id: 'ckpt-safe' }]),
    (err) => err?.status === 403 && err?.code === 'gbridge/symlink_not_allowed',
  );
  const getSymRes = await invokeCoreHttp(core, 'GET', '/workspaces/ws-r52/checkpoints');
  assert.equal(getSymRes.statusCode, 403);
  assert.equal(getSymRes.json().error?.code, 'gbridge/symlink_not_allowed');
  const postSymRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r52/checkpoints', { body: { label: 'blocked' } });
  assert.equal(postSymRes.statusCode, 403);
  assert.equal(postSymRes.json().error?.code, 'gbridge/symlink_not_allowed');
  assert.equal(readFileSync(outsideFile, 'utf8'), outsideOrig, 'symlink target must not be overwritten');
  assert.equal(lstatSync(manifestPath).isSymbolicLink(), true, 'symlink must not be replaced');
  assert.deepEqual(
    readdirSync(gitMetaDir).filter((n) => n.startsWith('grassbag-checkpoints.json.tmp.')),
    [],
    'no temp manifest files may remain after rejected write',
  );
  rmSync(manifestPath);

  // 2. Dangling symlink: read and write both refuse without creating outside target
  const danglingTarget = join(outsideDir, 'must-not-be-created.json');
  symlinkSync(danglingTarget, manifestPath);
  await assert.rejects(
    () => readCheckpointsManifest(gitMetaDir),
    (err) => err?.status === 403 && err?.code === 'gbridge/symlink_not_allowed',
  );
  await assert.rejects(
    () => writeCheckpointsManifest(gitMetaDir, [{ id: 'ckpt-safe' }]),
    (err) => err?.status === 403 && err?.code === 'gbridge/symlink_not_allowed',
  );
  assert.equal(existsSync(danglingTarget), false);
  rmSync(manifestPath);

  // 3. Directory at manifest path: read and write both refuse
  mkdirSync(manifestPath);
  await assert.rejects(
    () => readCheckpointsManifest(gitMetaDir),
    (err) => err?.status === 400 && err?.code === 'gbridge/not_a_regular_file',
  );
  await assert.rejects(
    () => writeCheckpointsManifest(gitMetaDir, [{ id: 'ckpt-safe' }]),
    (err) => err?.status === 400 && err?.code === 'gbridge/not_a_regular_file',
  );
  rmSync(manifestPath, { recursive: true, force: true });

  // 4. FIFO at manifest path: rejected without blocking
  if (tryCreateFifo(manifestPath)) {
    await assert.rejects(
      () => readCheckpointsManifest(gitMetaDir),
      (err) => err?.status === 400 && err?.code === 'gbridge/not_a_regular_file',
    );
    await assert.rejects(
      () => writeCheckpointsManifest(gitMetaDir, [{ id: 'ckpt-safe' }]),
      (err) => err?.status === 400 && err?.code === 'gbridge/not_a_regular_file',
    );
    rmSync(manifestPath, { force: true });
  }

  // 5. Oversized manifest (> 2 MiB): rejected with 413 file_too_large
  writeFileSync(manifestPath, Buffer.alloc(2 * 1024 * 1024 + 64, 0x20));
  await assert.rejects(
    () => readCheckpointsManifest(gitMetaDir),
    (err) => err?.status === 413 && err?.code === 'gbridge/file_too_large',
  );
  rmSync(manifestPath, { force: true });

  // 6. Legitimate atomic write produces regular file with 0o600 permissions (POSIX) and zero temp residuals
  await writeCheckpointsManifest(gitMetaDir, [{ id: 'ckpt-ok-1', label: 'ok' }]);
  const st = lstatSync(manifestPath);
  assert.equal(st.isFile(), true);
  if (process.platform !== 'win32') {
    assert.equal(st.mode & 0o777, 0o600, `expected manifest mode 0o600, got 0o${(st.mode & 0o777).toString(8)}`);
  }
  const loaded = await readCheckpointsManifest(gitMetaDir);
  assert.equal(loaded.length, 1);
  assert.equal(loaded[0].id, 'ckpt-ok-1');
  assert.deepEqual(
    readdirSync(gitMetaDir).filter((n) => n.startsWith('grassbag-checkpoints.json.tmp.')),
    [],
  );
});

test('R52-A3: GET checkpoint diff isolates temp git index in private gitMetaDir instead of shared tmpdir and cleans up on success and error', async (t) => {
  const { root, wsDir, gitMetaDir, core } = makeCheckpointHarness(t);

  const createRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r52/checkpoints', {
    body: { label: 'diff-idx-isolation' },
  });
  assert.equal(createRes.statusCode, 201);
  const ckptId = createRes.json().checkpoint.id;
  writeFileSync(join(wsDir, 'app.txt'), 'v1\nline2\n', 'utf8');

  // Point TMPDIR/TEMP/TMP to a nonexistent directory so any shared-tmpdir index creation would fail immediately
  const realSharedTmp = tmpdir();
  const prevTmpEnv = { TMPDIR: process.env.TMPDIR, TEMP: process.env.TEMP, TMP: process.env.TMP };
  const bogusTmp = join(root, 'nonexistent-shared-tmp');
  process.env.TMPDIR = bogusTmp;
  process.env.TEMP = bogusTmp;
  process.env.TMP = bogusTmp;
  t.after(() => {
    for (const [k, v] of Object.entries(prevTmpEnv)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
  });

  const sharedBefore = new Set(readdirSync(realSharedTmp).filter((n) => n.startsWith('gb-ckpt-diff-idx-')));

  const diffRes = await invokeCoreHttp(core, 'GET', `/workspaces/ws-r52/checkpoints/${ckptId}/diff`);
  assert.equal(diffRes.statusCode, 200, `diff should not depend on shared tmpdir: ${diffRes.bodyText}`);
  assert.match(diffRes.json().diff, /\+line2/);

  // Nothing created in bogusTmp or leaked into real tmpdir or gitMetaDir
  assert.equal(existsSync(bogusTmp), false);
  const sharedAfter = readdirSync(realSharedTmp).filter((n) => n.startsWith('gb-ckpt-diff-idx-') && !sharedBefore.has(n));
  assert.deepEqual(sharedAfter, [], 'diff must not create temp index files in shared tmpdir');
  assert.deepEqual(
    readdirSync(gitMetaDir).filter((n) => n.startsWith('gb-ckpt-diff-idx-')),
    [],
    'diff must clean up temp index in gitMetaDir on success',
  );

  // Error path (invalid treeSha forces git read-tree failure): still cleans up any temp index
  await writeCheckpointsManifest(gitMetaDir, [{ id: 'ckpt-bad-tree', label: 'bad', treeSha: '0'.repeat(40) }]);
  const errDiffRes = await invokeCoreHttp(core, 'GET', '/workspaces/ws-r52/checkpoints/ckpt-bad-tree/diff');
  assert.ok(errDiffRes.statusCode >= 400, `expected error status for bad treeSha, got ${errDiffRes.statusCode}`);
  assert.deepEqual(
    readdirSync(gitMetaDir).filter((n) => n.startsWith('gb-ckpt-diff-idx-')),
    [],
    'diff must clean up temp index in gitMetaDir on error',
  );
});
