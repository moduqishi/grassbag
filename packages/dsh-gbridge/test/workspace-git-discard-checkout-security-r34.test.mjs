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
import { isProtectedGitPath } from '../lib/domains/workspace.js';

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

function makeGitWorkspaceHarness(t) {
  const root = mkdtempSync(join(tmpdir(), 'gb-git-sec-r34-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-git-home-r34-'));
  t.after(() => {
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  });
  const rawWsDir = join(root, 'ws');
  mkdirSync(rawWsDir, { recursive: true });
  const wsDir = realpathSync(rawWsDir);

  runGit(wsDir, ['init', '-b', 'main']);
  writeFileSync(join(wsDir, 'tracked.txt'), 'original-content\n');
  runGit(wsDir, ['add', 'tracked.txt']);
  runGit(wsDir, ['commit', '-m', 'init']);

  const ownerPeer = { principal: { kind: 'owner' } };
  const ctx = {
    get(key) {
      if (key === 'workspaceRegistry') {
        return {
          list: () => [{ id: 'ws-r34', path: wsDir, title: 'R34GitWs', sessionIds: [] }],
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
  return { root: realpathSync(root), wsDir, core };
}

test('R34-A1: isProtectedGitPath identifies case variants and nested .git segments', () => {
  for (const p of [
    '.git',
    '.GIT',
    '.Git/config',
    '.gIt/hooks/pre-commit',
    'sub/.git',
    'sub/.GIT/config',
    'a/b/.GiT/HEAD',
    'sub\\.GIT\\hooks\\pre-commit',
  ]) {
    assert.equal(isProtectedGitPath(p), true, `expected protected: ${p}`);
  }

  for (const p of [
    '',
    '.',
    '.gitignore',
    '.github/workflows/ci.yml',
    'src/.gitkeep',
    'normal.txt',
  ]) {
    assert.equal(isProtectedGitPath(p), false, `expected allowed: ${p}`);
  }
});

test('R34-A1: git stage/unstage/discard reject case-variant and nested .git paths and symlink escapes', async (t) => {
  const { root, wsDir, core } = makeGitWorkspaceHarness(t);

  const nestedGitDir = join(wsDir, 'sub', '.git');
  mkdirSync(nestedGitDir, { recursive: true });
  writeFileSync(join(nestedGitDir, 'config'), '[core]\n\tbare = false\n');
  const origGitConfig = readFileSync(join(wsDir, '.git', 'config'), 'utf8');

  // Symlink pointing to .git directory
  symlinkSync('.git', join(wsDir, 'git-dir-link'));

  // Escaping parent symlink
  const outsideDir = join(root, 'outside');
  mkdirSync(outsideDir, { recursive: true });
  const outsideVictim = join(outsideDir, 'victim.txt');
  writeFileSync(outsideVictim, 'do-not-touch');
  symlinkSync(outsideDir, join(wsDir, 'escape-parent'));

  const protectedPaths = [
    '.git/config',
    '.GIT/config',
    '.Git/hooks/pre-commit',
    '.gIt',
    'sub/.git/config',
    'sub/.GIT/config',
    'git-dir-link/config',
  ];

  for (const endpoint of ['/workspaces/ws-r34/git/stage', '/workspaces/ws-r34/git/unstage', '/workspaces/ws-r34/git/discard']) {
    for (const target of protectedPaths) {
      const res = await invokeCoreHttp(core, 'POST', endpoint, {
        body: { paths: [target] },
      });
      assert.equal(res.statusCode, 403, `${endpoint} ${target} should be 403, got ${res.statusCode}: ${res.bodyText}`);
      assert.equal(res.json().error?.code, 'gbridge/protected_path');
    }

    for (const escapePath of ['escape-parent/victim.txt', '../outside/victim.txt']) {
      const res = await invokeCoreHttp(core, 'POST', endpoint, {
        body: { paths: [escapePath] },
      });
      assert.equal(res.statusCode, 403, `${endpoint} ${escapePath} should be 403, got ${res.statusCode}: ${res.bodyText}`);
      assert.equal(res.json().error?.code, 'gbridge/path_outside_workspace');
    }

    // Workspace root '.' must not be accepted as a valid discard/stage path
    const rootRes = await invokeCoreHttp(core, 'POST', endpoint, {
      body: { paths: ['.'] },
    });
    assert.equal(rootRes.statusCode, 400, `${endpoint} '.' should be 400`);
    assert.equal(rootRes.json().error?.code, 'gbridge/validation_error');
  }

  // Ensure protected files and outside victim are untouched
  assert.equal(readFileSync(join(wsDir, '.git', 'config'), 'utf8'), origGitConfig);
  assert.match(readFileSync(join(nestedGitDir, 'config'), 'utf8'), /bare = false/);
  assert.equal(readFileSync(outsideVictim, 'utf8'), 'do-not-touch');

  // Non-.git dotfiles like .gitignore remain permitted
  writeFileSync(join(wsDir, '.gitignore'), 'node_modules/\n');
  const stageGitignore = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r34/git/stage', {
    body: { paths: ['.gitignore'] },
  });
  assert.equal(stageGitignore.statusCode, 200);
  const unstageGitignore = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r34/git/unstage', {
    body: { paths: ['.gitignore'] },
  });
  assert.equal(unstageGitignore.statusCode, 200);
  const discardGitignore = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r34/git/discard', {
    body: { paths: ['.gitignore'] },
  });
  assert.equal(discardGitignore.statusCode, 200);
  assert.equal(existsSync(join(wsDir, '.gitignore')), false);
});

test('R34-A1: git/discard unlinks untracked symlinks without following or deleting their targets', async (t) => {
  const { root, wsDir, core } = makeGitWorkspaceHarness(t);

  // In-workspace targets
  const realDir = join(wsDir, 'important-dir');
  mkdirSync(realDir, { recursive: true });
  writeFileSync(join(realDir, 'keep.txt'), 'precious-dir-data');
  const realFile = join(wsDir, 'important.txt');
  writeFileSync(realFile, 'precious-file-data');
  const origGitConfig = readFileSync(join(wsDir, '.git', 'config'), 'utf8');

  // Outside target
  const outsideDir = join(root, 'outside');
  mkdirSync(outsideDir, { recursive: true });
  const outsideVictim = join(outsideDir, 'victim.txt');
  writeFileSync(outsideVictim, 'outside-precious-data');

  // Untracked symlinks
  const dirLink = join(wsDir, 'dir-link');
  const fileLink = join(wsDir, 'file-link');
  const outsideLink = join(wsDir, 'outside-link');
  const gitCfgLink = join(wsDir, 'git-cfg-link');
  const danglingLink = join(wsDir, 'dangling-link');
  symlinkSync('important-dir', dirLink);
  symlinkSync('important.txt', fileLink);
  symlinkSync(outsideVictim, outsideLink);
  symlinkSync('.git/config', gitCfgLink);
  symlinkSync('./does-not-exist', danglingLink);

  const res = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r34/git/discard', {
    body: { paths: ['dir-link', 'file-link', 'outside-link', 'git-cfg-link', 'dangling-link'] },
  });
  assert.equal(res.statusCode, 200, `discard symlinks failed: ${res.bodyText}`);
  assert.equal(res.json().discarded, true);

  // All symlink entries are removed
  assert.equal(lstatExists(dirLink), false);
  assert.equal(lstatExists(fileLink), false);
  assert.equal(lstatExists(outsideLink), false);
  assert.equal(lstatExists(gitCfgLink), false);
  assert.equal(lstatExists(danglingLink), false);

  // All symlink targets remain completely intact
  assert.equal(existsSync(realDir), true);
  assert.equal(readFileSync(join(realDir, 'keep.txt'), 'utf8'), 'precious-dir-data');
  assert.equal(readFileSync(realFile, 'utf8'), 'precious-file-data');
  assert.equal(readFileSync(outsideVictim, 'utf8'), 'outside-precious-data');
  assert.equal(readFileSync(join(wsDir, '.git', 'config'), 'utf8'), origGitConfig);
});

test('R34-A1: git/discard parses ls-files -z safely for newlines, quotes, unicode, and mixed tracked/untracked', async (t) => {
  const { wsDir, core } = makeGitWorkspaceHarness(t);

  // Sibling file that would be mistakenly deleted if newline splitting were used
  const keepFile = join(wsDir, 'keep.txt');
  writeFileSync(keepFile, 'must-survive');

  // Untracked file with embedded newline matching sibling filename (POSIX)
  const newlineName = 'prefix\nkeep.txt';
  const newlinePath = join(wsDir, newlineName);
  let supportsNewlineNames = true;
  try {
    writeFileSync(newlinePath, 'untracked-with-newline');
  } catch {
    supportsNewlineNames = false;
  }

  // Untracked file with spaces, quotes, and unicode
  const unicodeName = 'my "quoted" 文件.txt';
  const unicodePath = join(wsDir, unicodeName);
  writeFileSync(unicodePath, 'untracked-unicode');

  // Modify tracked file
  writeFileSync(join(wsDir, 'tracked.txt'), 'dirty-modification\n');

  const discardTargets = ['tracked.txt', unicodeName];
  if (supportsNewlineNames) {
    discardTargets.push(newlineName);
  }

  const res = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r34/git/discard', {
    body: { paths: discardTargets },
  });
  assert.equal(res.statusCode, 200, `discard failed: ${res.bodyText}`);
  assert.equal(res.json().discarded, true);

  // Tracked file restored, untracked files removed, sibling keep.txt untouched
  assert.equal(readFileSync(join(wsDir, 'tracked.txt'), 'utf8'), 'original-content\n');
  assert.equal(existsSync(unicodePath), false);
  if (supportsNewlineNames) {
    assert.equal(existsSync(newlinePath), false);
  }
  assert.equal(readFileSync(keepFile, 'utf8'), 'must-survive');
});

test('R34-A1: git/checkout blocks flag injection and ASCII control characters while allowing valid branches', async (t) => {
  const { wsDir, core } = makeGitWorkspaceHarness(t);

  // Create a second branch and switch back to main so `git checkout -` would actually switch if unguarded
  runGit(wsDir, ['checkout', '-b', 'prev-branch']);
  runGit(wsDir, ['checkout', 'main']);
  assert.equal(runGit(wsDir, ['rev-parse', '--abbrev-ref', 'HEAD']), 'main');

  const maliciousBranches = [
    '-',
    '--',
    '-b',
    '-B',
    '-f',
    '--force',
    '--orphan',
    '--detach',
    '--track',
    '-evil',
    'feat\x00evil',
    'feat\n--force',
    'feat\rbar',
    'feat\tbar',
    'feat\x1b[31m',
    'feat\x7f',
    '\nprev-branch',
    'prev-branch\n',
    'feat..bar',
    'feat~1',
  ];

  for (const branch of maliciousBranches) {
    for (const create of [false, true]) {
      const res = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r34/git/checkout', {
        body: { branch, create },
      });
      assert.equal(
        res.statusCode,
        400,
        `checkout(branch=${JSON.stringify(branch)}, create=${create}) should be 400, got ${res.statusCode}: ${res.bodyText}`,
      );
      assert.equal(res.json().error?.code, 'gbridge/invalid_branch_name');
    }
  }

  // HEAD must still be on main (not switched to prev-branch or detached)
  assert.equal(runGit(wsDir, ['rev-parse', '--abbrev-ref', 'HEAD']), 'main');

  // Empty branch returns validation_error
  const emptyRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r34/git/checkout', {
    body: { branch: '   ' },
  });
  assert.equal(emptyRes.statusCode, 400);
  assert.equal(emptyRes.json().error?.code, 'gbridge/validation_error');

  // Normal branch creation works
  const createRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r34/git/checkout', {
    body: { branch: 'feature/r34-safe', create: true },
  });
  assert.equal(createRes.statusCode, 200, `create branch failed: ${createRes.bodyText}`);
  assert.equal(createRes.json().switched, true);
  assert.equal(createRes.json().branch, 'feature/r34-safe');
  assert.equal(runGit(wsDir, ['rev-parse', '--abbrev-ref', 'HEAD']), 'feature/r34-safe');

  // Normal branch switch (including surrounding spaces) works
  const switchRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-r34/git/checkout', {
    body: { branch: '  main  ', create: false },
  });
  assert.equal(switchRes.statusCode, 200, `switch branch failed: ${switchRes.bodyText}`);
  assert.equal(switchRes.json().switched, true);
  assert.equal(switchRes.json().branch, 'main');
  assert.equal(runGit(wsDir, ['rev-parse', '--abbrev-ref', 'HEAD']), 'main');
});
