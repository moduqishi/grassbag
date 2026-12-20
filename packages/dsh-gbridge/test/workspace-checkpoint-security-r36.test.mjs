import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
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

async function invokeCoreHttp(core, method, path, { body, token = 'test-tok' } = {}) {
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

function lstatExists(p) {
  try {
    lstatSync(p);
    return true;
  } catch (err) {
    if (err?.code === 'ENOENT') return false;
    throw err;
  }
}

function makeCheckpointHarness(t) {
  const root = mkdtempSync(join(tmpdir(), 'gb-ckpt-sec-r36-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-ckpt-home-r36-'));
  t.after(() => {
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  });
  const rawWsDir = join(root, 'ws');
  mkdirSync(rawWsDir, { recursive: true });
  const wsDir = realpathSync(rawWsDir);

  runGit(wsDir, ['init', '-b', 'main']);
  writeFileSync(join(wsDir, 'base.txt'), 'base-v1\n', 'utf8');
  runGit(wsDir, ['add', 'base.txt']);
  runGit(wsDir, ['commit', '-m', 'init']);

  const ownerPeer = { principal: { kind: 'owner' } };
  const ctx = {
    get(key) {
      if (key === 'workspaceRegistry') {
        return {
          list: () => [{ id: 'ws-r36', path: wsDir, title: 'R36CkptWs', sessionIds: [] }],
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
  const core = createGbridgeCore(ctx, { dshHome, token: 'test-tok' });
  t.after(() => {
    core.dispose();
  });
  return { root: realpathSync(root), wsDir, core };
}

async function createCheckpoint(core, label = 'snap') {
  const res = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r36/checkpoints', {
    body: { label },
  });
  assert.equal(res.statusCode, 201, `create checkpoint failed: ${res.bodyText}`);
  return res.json().checkpoint.id;
}

test('R36-A1: checkpoint/restore blocks .GIT case variants, nested .git, and symlink escapes', async (t) => {
  const { root, wsDir, core } = makeCheckpointHarness(t);
  const ckptId = await createCheckpoint(core, 'c1');

  const nestedGitDir = join(wsDir, 'sub', '.git');
  mkdirSync(nestedGitDir, { recursive: true });
  writeFileSync(join(nestedGitDir, 'config'), '[core]\n\tbare = false\n', 'utf8');
  const origGitConfig = readFileSync(join(wsDir, '.git', 'config'), 'utf8');

  // Symlink pointing to .git directory
  symlinkSync('.git', join(wsDir, 'git-dir-link'));

  // Escaping parent symlink
  const outsideDir = join(root, 'outside');
  mkdirSync(outsideDir, { recursive: true });
  const outsideVictim = join(outsideDir, 'victim.txt');
  writeFileSync(outsideVictim, 'do-not-touch', 'utf8');
  symlinkSync(outsideDir, join(wsDir, 'escape-parent'));

  const blockedPaths = [
    '.git',
    '.GIT',
    '.git/config',
    '.GIT/config',
    '.Git/hooks/pre-commit',
    '.gIt/HEAD',
    'sub/.git',
    'sub/.git/config',
    'sub/.GIT/config',
    'a/b/.GiT/hooks/pre-commit',
    'git-dir-link/config',
    'escape-parent/victim.txt',
    '../outside/victim.txt',
  ];

  for (const target of blockedPaths) {
    const res = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r36/checkpoints/restore', {
      body: { id: ckptId, paths: [target], skipAutoBackup: true },
    });
    assert.equal(res.statusCode, 403, `restore ${target} should be 403, got ${res.statusCode}: ${res.bodyText}`);
    assert.equal(res.json().error?.code, 'gbridge/path_outside_workspace');
  }

  // Protected internals and outside victim remain untouched
  assert.equal(readFileSync(join(wsDir, '.git', 'config'), 'utf8'), origGitConfig);
  assert.match(readFileSync(join(nestedGitDir, 'config'), 'utf8'), /bare = false/);
  assert.equal(readFileSync(outsideVictim, 'utf8'), 'do-not-touch');

  // Non-.git dotfiles like .gitignore remain permitted
  writeFileSync(join(wsDir, '.gitignore'), 'dist/\n', 'utf8');
  const restoreGitignore = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r36/checkpoints/restore', {
    body: { id: ckptId, paths: ['.gitignore'], skipAutoBackup: true },
  });
  assert.equal(restoreGitignore.statusCode, 200, `restore .gitignore failed: ${restoreGitignore.bodyText}`);
  assert.equal(existsSync(join(wsDir, '.gitignore')), false);
});

test('R36-A1: partial and full checkpoint/restore unlink symlinks (including dangling) without deleting targets', async (t) => {
  const { root, wsDir, core } = makeCheckpointHarness(t);

  // In-workspace targets present before checkpoint
  const realDir = join(wsDir, 'important-dir');
  mkdirSync(realDir, { recursive: true });
  writeFileSync(join(realDir, 'keep.txt'), 'precious-dir-data', 'utf8');
  const realFile = join(wsDir, 'important.txt');
  writeFileSync(realFile, 'precious-file-data', 'utf8');
  const origGitConfig = readFileSync(join(wsDir, '.git', 'config'), 'utf8');

  const ckptId = await createCheckpoint(core, 'before-symlinks');

  // Outside targets
  const outsideDir = join(root, 'outside');
  mkdirSync(outsideDir, { recursive: true });
  const outsideFile = join(outsideDir, 'secret.txt');
  writeFileSync(outsideFile, 'outside-secret', 'utf8');
  const outsideSubDir = join(outsideDir, 'nested');
  mkdirSync(outsideSubDir, { recursive: true });
  const outsideNestedFile = join(outsideSubDir, 'stay.txt');
  writeFileSync(outsideNestedFile, 'outside-dir-secret', 'utf8');

  // 1. Partial restore: symlinks inside workspace (dir, file, .git/config, dangling)
  const partialDirLink = join(wsDir, 'dir-link');
  const partialFileLink = join(wsDir, 'file-link');
  const partialGitCfgLink = join(wsDir, 'git-cfg-link');
  const partialDanglingLink = join(wsDir, 'dangling-link');
  symlinkSync('important-dir', partialDirLink);
  symlinkSync('important.txt', partialFileLink);
  symlinkSync('.git/config', partialGitCfgLink);
  symlinkSync('./does-not-exist', partialDanglingLink);

  const partialRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r36/checkpoints/restore', {
    body: {
      id: ckptId,
      paths: ['dir-link', 'file-link', 'git-cfg-link', 'dangling-link'],
      skipAutoBackup: true,
    },
  });
  assert.equal(partialRes.statusCode, 200, `partial restore symlinks failed: ${partialRes.bodyText}`);
  assert.equal(partialRes.json().restored, true);

  assert.equal(lstatExists(partialDirLink), false);
  assert.equal(lstatExists(partialFileLink), false);
  assert.equal(lstatExists(partialGitCfgLink), false);
  assert.equal(lstatExists(partialDanglingLink), false);

  assert.equal(readFileSync(join(realDir, 'keep.txt'), 'utf8'), 'precious-dir-data');
  assert.equal(readFileSync(realFile, 'utf8'), 'precious-file-data');
  assert.equal(readFileSync(join(wsDir, '.git', 'config'), 'utf8'), origGitConfig);

  // 2. Full restore: symlinks pointing inside, outside (file & dir), .git, and dangling (inside & outside)
  const fullDirLink = join(wsDir, 'full-dir-link');
  const fullOutsideFileLink = join(wsDir, 'full-outside-file-link');
  const fullOutsideDirLink = join(wsDir, 'full-outside-dir-link');
  const fullGitCfgLink = join(wsDir, 'full-git-cfg-link');
  const fullDanglingIn = join(wsDir, 'full-dangling-in');
  const fullDanglingOut = join(wsDir, 'full-dangling-out');
  symlinkSync('important-dir', fullDirLink);
  symlinkSync(outsideFile, fullOutsideFileLink);
  symlinkSync(outsideSubDir, fullOutsideDirLink);
  symlinkSync('.git/config', fullGitCfgLink);
  symlinkSync('./still-missing', fullDanglingIn);
  symlinkSync(join(outsideDir, 'missing-target'), fullDanglingOut);

  const fullRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r36/checkpoints/restore', {
    body: { id: ckptId, skipAutoBackup: true },
  });
  assert.equal(fullRes.statusCode, 200, `full restore symlinks failed: ${fullRes.bodyText}`);
  assert.equal(fullRes.json().restored, true);
  assert.equal(fullRes.json().partial, false);

  assert.equal(lstatExists(fullDirLink), false);
  assert.equal(lstatExists(fullOutsideFileLink), false);
  assert.equal(lstatExists(fullOutsideDirLink), false);
  assert.equal(lstatExists(fullGitCfgLink), false);
  assert.equal(lstatExists(fullDanglingIn), false);
  assert.equal(lstatExists(fullDanglingOut), false);

  // All targets remain untouched
  assert.equal(readFileSync(join(realDir, 'keep.txt'), 'utf8'), 'precious-dir-data');
  assert.equal(readFileSync(realFile, 'utf8'), 'precious-file-data');
  assert.equal(readFileSync(outsideFile, 'utf8'), 'outside-secret');
  assert.equal(readFileSync(outsideNestedFile, 'utf8'), 'outside-dir-secret');
  assert.equal(readFileSync(join(wsDir, '.git', 'config'), 'utf8'), origGitConfig);
});

test('R36-A1: checkpoint/restore uses NUL-delimited git output for newline and leading/trailing-space filenames', async (t) => {
  const { wsDir, core } = makeCheckpointHarness(t);

  // Files that must survive rollback: keep.txt and a file with leading/trailing spaces
  const keepPath = join(wsDir, 'keep.txt');
  writeFileSync(keepPath, 'keep-v1\n', 'utf8');
  const spacedKeepName = ' spaced-keep.txt ';
  const spacedKeepPath = join(wsDir, spacedKeepName);
  let supportsSpacedNames = true;
  try {
    writeFileSync(spacedKeepPath, 'spaced-keep-v1\n', 'utf8');
  } catch {
    supportsSpacedNames = false;
  }

  const ckptId = await createCheckpoint(core, 'with-special-names');

  // Add post-checkpoint files: embedded newline targeting sibling keep.txt, and leading/trailing spaces
  const newlineName = 'prefix\nkeep.txt';
  const newlinePath = join(wsDir, newlineName);
  let supportsNewlineNames = true;
  try {
    writeFileSync(newlinePath, 'post-checkpoint-newline\n', 'utf8');
  } catch {
    supportsNewlineNames = false;
  }

  const spacedDropName = ' spaced-drop.txt ';
  const spacedDropPath = join(wsDir, spacedDropName);
  if (supportsSpacedNames) {
    writeFileSync(spacedDropPath, 'post-checkpoint-spaced\n', 'utf8');
    writeFileSync(spacedKeepPath, 'spaced-keep-modified\n', 'utf8');
  }
  writeFileSync(keepPath, 'keep-modified\n', 'utf8');

  const fullRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r36/checkpoints/restore', {
    body: { id: ckptId, skipAutoBackup: true },
  });
  assert.equal(fullRes.statusCode, 200, `full restore special filenames failed: ${fullRes.bodyText}`);
  assert.equal(fullRes.json().restored, true);

  // keep.txt restored to v1 (not deleted by newline-split confusion)
  assert.equal(readFileSync(keepPath, 'utf8'), 'keep-v1\n');
  if (supportsNewlineNames) {
    assert.equal(existsSync(newlinePath), false);
  }
  if (supportsSpacedNames) {
    assert.equal(readFileSync(spacedKeepPath, 'utf8'), 'spaced-keep-v1\n');
    assert.equal(existsSync(spacedDropPath), false);
  }
});

test('R36-A1: checkpoint/diff reports +<symlink> for added symlinks without following or leaking targets', async (t) => {
  const { root, wsDir, core } = makeCheckpointHarness(t);

  writeFileSync(join(wsDir, 'inside.txt'), 'inside-secret-body\n', 'utf8');
  const ckptId = await createCheckpoint(core, 'before-diff-symlinks');

  const outsideDir = join(root, 'outside');
  mkdirSync(outsideDir, { recursive: true });
  const outsideSecret = join(outsideDir, 'outside-secret.txt');
  writeFileSync(outsideSecret, 'TOP-SECRET-OUTSIDE-CONTENT\n', 'utf8');

  symlinkSync('inside.txt', join(wsDir, 'added-in-link'));
  symlinkSync(outsideSecret, join(wsDir, 'added-out-link'));
  symlinkSync('./nonexistent-target', join(wsDir, 'added-dangling-link'));

  const diffRes = await invokeCoreHttp(core, 'GET', `/workspaces/ws-r36/checkpoints/${encodeURIComponent(ckptId)}/diff`);
  assert.equal(diffRes.statusCode, 200, `checkpoint diff failed: ${diffRes.bodyText}`);
  const payload = diffRes.json();

  for (const linkName of ['added-in-link', 'added-out-link', 'added-dangling-link']) {
    const entry = payload.files.find((f) => f.path === linkName);
    assert.ok(entry, `expected diff entry for ${linkName}`);
    assert.equal(entry.status, 'added');
    assert.equal(entry.additions, 1, `expected additions=1 for ${linkName}`);
    assert.match(entry.diff, /new file mode 120000/, `expected mode 120000 for ${linkName}`);
    assert.match(entry.diff, /\+<symlink>/, `expected +<symlink> for ${linkName}`);
    assert.doesNotMatch(entry.diff, /inside-secret-body/);
    assert.doesNotMatch(entry.diff, /TOP-SECRET-OUTSIDE-CONTENT/);
  }
});
