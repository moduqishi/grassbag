import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';

import { createGbridgeCore } from '../lib/index.js';
import { fallbackGitDiff, hasGitMarkerUpward } from '../lib/domains/workspace.js';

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

async function invokeCoreHttp(core, method, path, { body, token = 'test-tok', mode = 'lan' } = {}) {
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
  await core.handleHttp(req, res, { mode, bearerToken: token, lanPort: 3081 });
  return res;
}

test('system.js forces loginSource="web" when GBRIDGE_LOCAL_IOS=1 even in lan mode, while keeping desktop/Android unchanged', async () => {
  const prevIos = process.env.GBRIDGE_LOCAL_IOS;
  const capturedPayloads = [];
  const fakeGateway = {
    peerReady: true,
    listEndpoints: () => ['account/startSignIn', 'account/getState'],
    has: (ep) => ep === 'account/startSignIn' || ep === 'account/getState',
    call: async (ep, payload) => {
      if (ep === 'account/startSignIn') {
        capturedPayloads.push(payload);
        return { authorizeUrl: 'https://platform.deepseek.com/oauth?state=ok' };
      }
      if (ep === 'account/getState') {
        return { status: 'waiting-browser' };
      }
      return {};
    },
  };

  let profileName = 'web';
  const ctx = {
    logger: { info() {}, warn() {}, error() {}, debug() {} },
    get(key) {
      if (key === 'profileContext') return { name: profileName };
      if (key === 'webServer') return { port: 3080, origin: 'http://127.0.0.1:3080' };
      return null;
    },
  };

  const core = createGbridgeCore(ctx, { gateway: fakeGateway, token: 'test-tok' });
  try {
    // 1. iOS local loopback TCP runs in mode='lan': MUST force loginSource='web'
    process.env.GBRIDGE_LOCAL_IOS = '1';
    profileName = 'web';
    let res = await invokeCoreHttp(core, 'POST', '/account/startSignIn', { body: {}, mode: 'lan' });
    assert.equal(res.statusCode, 200);
    assert.equal(capturedPayloads.at(-1)?.loginSource, 'web');

    // Even if profileContext happens to report desktop under GBRIDGE_LOCAL_IOS=1, iOS still forces 'web'
    profileName = 'desktop';
    res = await invokeCoreHttp(core, 'POST', '/account/startSignIn', { body: {}, mode: 'lan' });
    assert.equal(res.statusCode, 200);
    assert.equal(capturedPayloads.at(-1)?.loginSource, 'web');

    // 2. Non-iOS LAN mode preserves existing 'desktop' default
    delete process.env.GBRIDGE_LOCAL_IOS;
    profileName = 'web';
    res = await invokeCoreHttp(core, 'POST', '/account/startSignIn', { body: {}, mode: 'lan' });
    assert.equal(res.statusCode, 200);
    assert.equal(capturedPayloads.at(-1)?.loginSource, 'desktop');

    // 3. Non-iOS UDS (Android) preserves 'web' default
    profileName = 'web';
    res = await invokeCoreHttp(core, 'POST', '/account/startSignIn', { body: {}, mode: 'uds' });
    assert.equal(res.statusCode, 200);
    assert.equal(capturedPayloads.at(-1)?.loginSource, 'web');

    // 4. Desktop profile on UDS preserves 'desktop' default
    profileName = 'desktop';
    res = await invokeCoreHttp(core, 'POST', '/account/startSignIn', { body: {}, mode: 'uds' });
    assert.equal(res.statusCode, 200);
    assert.equal(capturedPayloads.at(-1)?.loginSource, 'desktop');

    // 5. Explicit loginSource override in request body is still respected
    process.env.GBRIDGE_LOCAL_IOS = '1';
    res = await invokeCoreHttp(core, 'POST', '/account/startSignIn', {
      body: { loginSource: 'desktop' },
      mode: 'lan',
    });
    assert.equal(res.statusCode, 200);
    assert.equal(capturedPayloads.at(-1)?.loginSource, 'desktop');
  } finally {
    if (prevIos === undefined) delete process.env.GBRIDGE_LOCAL_IOS;
    else process.env.GBRIDGE_LOCAL_IOS = prevIos;
    core.dispose();
  }
});

test('workspace.js short-circuits non-Git directories via upward .git scan with ZERO git subprocesses', async () => {
  const root = mkdtempSync(join(tmpdir(), 'gb-nogit-shortcircuit-'));
  const prevPath = process.env.PATH;
  try {
    const nonGitWs = join(root, 'plain-workspace', 'nested');
    mkdirSync(nonGitWs, { recursive: true });
    writeFileSync(join(nonGitWs, 'hello.txt'), 'hello\n', 'utf8');

    // Install a canary `git` executable ahead of PATH: if workspace.js spawns `git` at all
    // for a non-Git directory, the canary writes a marker file and fails the test!
    const fakeBinDir = join(root, 'fake-bin');
    const gitInvokedMarker = join(root, 'git-was-invoked.marker');
    mkdirSync(fakeBinDir, { recursive: true });
    const fakeGit = join(fakeBinDir, 'git');
    writeFileSync(
      fakeGit,
      `#!/bin/sh\necho invoked >> "${gitInvokedMarker}"\nexit 1\n`,
      'utf8',
    );
    chmodSync(fakeGit, 0o755);
    process.env.PATH = `${fakeBinDir}:${prevPath || ''}`;

    assert.equal(hasGitMarkerUpward(nonGitWs), false);

    // 1. Direct fallbackGitDiff must short-circuit without spawning git
    const diffRes = await fallbackGitDiff(nonGitWs, 'uncommitted');
    assert.deepEqual(diffRes, { base: null, source: 'git-cli', files: [] });
    assert.equal(existsSync(gitInvokedMarker), false, 'fallbackGitDiff must not spawn git outside a Git repo');

    // 2. HTTP /git/status and /git/stage must also short-circuit without spawning git
    const ctx = {
      logger: { info() {}, warn() {}, error() {}, debug() {} },
      get(key) {
        if (key === 'workspaceRegistry') {
          return {
            list: () => [{ id: 'ws-plain', path: nonGitWs, title: 'Plain', sessionIds: [] }],
            archivedSessionIds: [],
            pinnedSessionIds: [],
          };
        }
        if (key === 'typertGateway') {
          return {
            claimsEndpoint: () => false,
            collectSrcClaims: () => [],
            invoke: async () => ({}),
          };
        }
        if (key === 'connection') {
          return { browserPeer: { principal: { kind: 'owner' } } };
        }
        return undefined;
      },
    };
    const core = createGbridgeCore(ctx, { token: 'test-tok' });
    try {
      const statusRes = await invokeCoreHttp(core, 'GET', '/workspaces/ws-plain/git/status');
      assert.equal(statusRes.statusCode, 200);
      assert.deepEqual(statusRes.json(), { v: 1, status: { isRepo: false } });
      assert.equal(existsSync(gitInvokedMarker), false, 'GET /git/status must not spawn git outside a Git repo');

      const stageRes = await invokeCoreHttp(core, 'POST', '/workspaces/ws-plain/git/stage', {
        body: { paths: ['hello.txt'] },
      });
      assert.equal(stageRes.statusCode, 400);
      assert.equal(stageRes.json()?.error?.code, 'gbridge/not_a_git_repo');
      assert.equal(existsSync(gitInvokedMarker), false, 'POST /git/stage must not spawn git outside a Git repo');
    } finally {
      core.dispose();
    }
  } finally {
    process.env.PATH = prevPath;
    rmSync(root, { recursive: true, force: true });
  }
});

test('hasGitMarkerUpward detects nested Git repo dirs and .git worktree files, and real repos still diff', async () => {
  const root = mkdtempSync(join(tmpdir(), 'gb-realgit-check-'));
  try {
    // 1. Real git repo with nested child directory
    const repoDir = join(root, 'repo');
    const nestedDir = join(repoDir, 'src', 'app');
    mkdirSync(nestedDir, { recursive: true });
    execFileSync('git', ['init'], { cwd: repoDir, stdio: 'ignore' });
    writeFileSync(join(nestedDir, 'index.js'), 'console.log(1);\n', 'utf8');

    assert.equal(hasGitMarkerUpward(repoDir), true);
    assert.equal(hasGitMarkerUpward(nestedDir), true);

    const diffRes = await fallbackGitDiff(nestedDir, 'uncommitted');
    assert.equal(diffRes.source, 'git-cli');
    assert.ok(diffRes.files.some((f) => f.path.endsWith('index.js')));

    // 2. Git worktree / submodule `.git` file marker
    const worktreeDir = join(root, 'wt');
    const wtSub = join(worktreeDir, 'pkg');
    mkdirSync(wtSub, { recursive: true });
    writeFileSync(join(worktreeDir, '.git'), 'gitdir: ../repo/.git/worktrees/wt\n', 'utf8');
    assert.equal(hasGitMarkerUpward(wtSub), true);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('workspace.js skips lsof port probing when GBRIDGE_LOCAL_IOS=1', async () => {
  const root = mkdtempSync(join(tmpdir(), 'gb-ios-skip-lsof-'));
  const prevPath = process.env.PATH;
  const prevIos = process.env.GBRIDGE_LOCAL_IOS;
  try {
    const fakeBinDir = join(root, 'fake-bin');
    const lsofMarker = join(root, 'lsof-was-invoked.marker');
    mkdirSync(fakeBinDir, { recursive: true });
    const fakeLsof = join(fakeBinDir, 'lsof');
    writeFileSync(
      fakeLsof,
      `#!/bin/sh\necho invoked >> "${lsofMarker}"\nexit 0\n`,
      'utf8',
    );
    chmodSync(fakeLsof, 0o755);
    process.env.PATH = `${fakeBinDir}:${prevPath || ''}`;
    process.env.GBRIDGE_LOCAL_IOS = '1';

    const fakeGateway = {
      peerReady: true,
      listEndpoints: () => [],
      has: () => false,
      call: async () => ({}),
    };
    const core = createGbridgeCore(
      { logger: { info() {}, warn() {}, error() {}, debug() {} } },
      { gateway: fakeGateway, token: 'test-tok' },
    );
    try {
      const res = await invokeCoreHttp(core, 'GET', '/ports');
      assert.equal(res.statusCode, 200);
      assert.ok(Array.isArray(res.json().ports));
      assert.equal(
        existsSync(lsofMarker),
        false,
        'GET /ports must NOT invoke lsof when GBRIDGE_LOCAL_IOS=1',
      );
    } finally {
      core.dispose();
    }
  } finally {
    process.env.PATH = prevPath;
    if (prevIos === undefined) delete process.env.GBRIDGE_LOCAL_IOS;
    else process.env.GBRIDGE_LOCAL_IOS = prevIos;
    rmSync(root, { recursive: true, force: true });
  }
});
