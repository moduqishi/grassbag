import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { createGbridgeCore } from '../lib/index.js';
import { assertContainedWorkspacePath } from '../lib/domains/workspace.js';
import { mountMiniAppTools } from '../lib/miniapp-tools.js';

function makeMockRes() {
  return {
    statusCode: 200,
    headers: {},
    bodyText: '',
    bodyChunks: [],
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
      const buf = typeof chunk === 'string' ? Buffer.from(chunk, 'utf8') : Buffer.from(chunk);
      this.bodyChunks.push(buf);
      this.bodyText += buf.toString('utf8');
      this.writableEnded = true;
    },
    buffer() {
      return Buffer.concat(this.bodyChunks);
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

test('assertContainedWorkspacePath rejects immediate symlink replacement pointing outside workspace (zero 10s TOCTOU cache window)', () => {
  const root = mkdtempSync(join(tmpdir(), 'gb-ws-realpath-toctou-'));
  try {
    const wsDir = join(root, 'workspace');
    const outsideDir = join(root, 'outside-secrets');
    const subDir = join(wsDir, 'sub');
    mkdirSync(subDir, { recursive: true });
    mkdirSync(outsideDir, { recursive: true });
    writeFileSync(join(subDir, 'note.txt'), 'safe-inside-content', 'utf8');
    writeFileSync(join(outsideDir, 'note.txt'), 'TOP_SECRET_OUTSIDE', 'utf8');

    // 1. Path initially points to a legitimate directory inside workspace -> passes containment check
    const firstDir = assertContainedWorkspacePath(wsDir, 'sub');
    const firstFile = assertContainedWorkspacePath(wsDir, 'sub/note.txt');
    assert.equal(firstDir.realBase, realpathSync(wsDir));
    assert.equal(firstDir.fullPath, realpathSync(subDir));
    assert.equal(firstFile.fullPath, realpathSync(join(subDir, 'note.txt')));

    // 2. Immediately swap the exact same path to a symlink targeting outside the workspace
    rmSync(subDir, { recursive: true, force: true });
    symlinkSync(outsideDir, subDir, 'dir');

    // 3. Must reject in real time (zero 10s SAFE_REALPATH_CACHE bypass window)
    assert.throws(
      () => assertContainedWorkspacePath(wsDir, 'sub'),
      (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
    );
    assert.throws(
      () => assertContainedWorkspacePath(wsDir, 'sub/note.txt'),
      (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
    );
    assert.throws(
      () => assertContainedWorkspacePath(wsDir, 'sub/nonexistent-new.txt'),
      (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
    );

    // 4. Dangling symlink pointing outside workspace is also rejected immediately
    const danglingPath = join(wsDir, 'dangling-escape');
    symlinkSync(join(outsideDir, 'future-secret.txt'), danglingPath);
    assert.throws(
      () => assertContainedWorkspacePath(wsDir, 'dangling-escape'),
      (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('workspace HTTP file endpoints immediately block reads/writes after in-place symlink swap without waiting for cache TTL', async () => {
  const root = mkdtempSync(join(tmpdir(), 'gb-ws-http-toctou-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-ws-http-home-'));
  try {
    const wsDir = join(root, 'workspace');
    const outsideDir = join(root, 'outside');
    const subDir = join(wsDir, 'docs');
    mkdirSync(subDir, { recursive: true });
    mkdirSync(outsideDir, { recursive: true });
    writeFileSync(join(subDir, 'readme.txt'), 'inside-workspace-v1', 'utf8');
    writeFileSync(join(outsideDir, 'readme.txt'), 'OUTSIDE_CONFIDENTIAL', 'utf8');

    const wsId = 'ws-toctou-1';
    const ownerPeer = { principal: { kind: 'owner' } };
    const ctx = {
      get(key) {
        if (key === 'workspaceRegistry') {
          return {
            list: () => [{ id: wsId, path: wsDir, title: 'ToctouTest', sessionIds: [] }],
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
          return { browserPeer: ownerPeer };
        }
        return undefined;
      },
    };

    const core = createGbridgeCore(ctx, { dshHome, token: 'test-tok' });
    try {
      // 1. Initial read & tree succeed while docs/ is a legitimate workspace directory
      const okRead = await invokeCoreHttp(core, 'GET', `/workspaces/${wsId}/files/read?path=docs/readme.txt`);
      assert.equal(okRead.statusCode, 200);
      assert.match(okRead.bodyText, /inside-workspace-v1/);

      const okTree = await invokeCoreHttp(core, 'GET', `/workspaces/${wsId}/files/tree?path=docs`);
      assert.equal(okTree.statusCode, 200);

      // 2. Immediately replace workspace/docs with a symlink to outside/
      rmSync(subDir, { recursive: true, force: true });
      symlinkSync(outsideDir, subDir, 'dir');

      // 3. Subsequent read, tree, and write MUST immediately fail with 403 gbridge/path_outside_workspace
      const blockedRead = await invokeCoreHttp(core, 'GET', `/workspaces/${wsId}/files/read?path=docs/readme.txt`);
      assert.equal(blockedRead.statusCode, 403);
      assert.equal(blockedRead.json().error.code, 'gbridge/path_outside_workspace');
      assert.doesNotMatch(blockedRead.bodyText, /OUTSIDE_CONFIDENTIAL/);

      const blockedTree = await invokeCoreHttp(core, 'GET', `/workspaces/${wsId}/files/tree?path=docs`);
      assert.equal(blockedTree.statusCode, 403);
      assert.equal(blockedTree.json().error.code, 'gbridge/path_outside_workspace');

      const blockedWrite = await invokeCoreHttp(core, 'PUT', `/workspaces/${wsId}/files/content`, {
        body: { path: 'docs/pwned.txt', content: 'escaped-write' },
      });
      assert.equal(blockedWrite.statusCode, 403);
      assert.equal(blockedWrite.json().error.code, 'gbridge/path_outside_workspace');
      assert.equal(existsSync(join(outsideDir, 'pwned.txt')), false, 'must never write outside workspace');
    } finally {
      core.dispose();
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('miniapp-tools passes resolved execCtx.session (without execCtx.agent.session) to miniAppSessionPolicy for both standard RPC and preview_push', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-miniapp-session-policy-'));
  try {
    const registeredTools = new Map();
    const observedPolicySessions = [];
    const sessionPresetMap = new Map([
      ['sess-full-1', 'danger-full-access'],
      ['sess-ro-2', 'read-only'],
    ]);

    const toolsService = {
      register(spec) {
        registeredTools.set(spec.name, spec);
        return () => {
          if (registeredTools.get(spec.name) === spec) {
            registeredTools.delete(spec.name);
          }
        };
      },
    };

    const permissionPresetsService = {
      current(session) {
        observedPolicySessions.push(session);
        const sid = session?.id ?? session?.header?.id;
        return sessionPresetMap.get(sid);
      },
      resolve(preset) {
        if (preset === 'danger-full-access') {
          return { sandbox: 'danger-full-access', approval: 'never' };
        }
        return { sandbox: 'read-only', approval: 'on-request' };
      },
    };

    const ctx = {
      get(name) {
        if (name === 'tools') return toolsService;
        if (name === 'permissionPresets') return permissionPresetsService;
        return null;
      },
      inject(deps, cb) {
        if (deps.includes('tools')) cb({ tools: toolsService });
        return () => {};
      },
    };

    const published = [];
    const mockHub = {
      clients: new Map([
        ['c-v3', { id: 'c-v3', welcomed: true, channels: new Set(['host', 'miniapp:v2', 'miniapp:v3']) }],
      ]),
      publish(channel, type, data) {
        published.push({ channel, type, data });
      },
    };

    const state = mountMiniAppTools(ctx, { hub: mockHub, dshHome: tempHome });
    try {
      // 1. Standard RPC (`miniapp_call_skill`) with ONLY `execCtx.session` (no `execCtx.agent.session`)
      const fullSession = { id: 'sess-full-1' };
      const callPromise = registeredTools.get('miniapp_call_skill').execute(
        { appId: 'ledger', skillId: 'add_expense', args: { amount: 18 } },
        { session: fullSession },
      );

      assert.equal(published.length, 1);
      assert.equal(observedPolicySessions[0], fullSession, 'miniAppSessionPolicy must receive execCtx.session');
      assert.equal(published[0].data.op, 'call_skill');
      assert.equal(published[0].data.sessionId, 'sess-full-1');
      assert.equal(published[0].data.sessionPolicy, 'full');

      state.resolveRpcResult(published[0].data.callId, { ok: true, summary: 'done' });
      const callOut = await callPromise;
      assert.equal(callOut.ok, true);

      // 2. `miniapp_preview_push` with ONLY `execCtx.session` (read-only preset)
      const roSession = { header: { id: 'sess-ro-2' } };
      const previewPromise = registeredTools.get('miniapp_preview_push').execute(
        {
          appId: 'demo-app',
          title: 'Demo',
          entryFile: 'App.tsx',
          files: {
            'App.tsx': 'import { Text } from "scripting"; export default function App() { return <Text>hi</Text>; }',
          },
        },
        { session: roSession },
      );

      assert.equal(published.length, 2);
      assert.equal(observedPolicySessions[1], roSession, 'miniAppSessionPolicy must receive execCtx.session for preview_push');
      assert.equal(published[1].data.op, 'preview_push');
      assert.equal(published[1].data.sessionId, 'sess-ro-2');
      assert.equal(published[1].data.sessionPolicy, 'read-only');

      state.resolveRpcResult(published[1].data.callId, { ok: true });
      const previewOut = await previewPromise;
      assert.equal(previewOut.ok, true);
    } finally {
      state.dispose();
    }
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
});

test('assertContainedWorkspacePath allows symlink-aliased workspace roots (e.g. /tmp <-> /private/tmp) while blocking escapes', () => {
  const root = mkdtempSync(join(tmpdir(), 'gb-ws-alias-root-'));
  try {
    const realParent = join(root, 'private-tmp', 'grassbag-ephemeral');
    const aliasParent = join(root, 'tmp-alias', 'grassbag-ephemeral');
    const wsDir = join(realParent, 'ephem-50182c10-a5f3-4a4a-b0d3-ed9b9efce550');
    const otherWsDir = join(realParent, 'ephem-other-session');
    const outsideDir = join(root, 'outside-secret');

    mkdirSync(join(wsDir, 'my folder'), { recursive: true });
    mkdirSync(otherWsDir, { recursive: true });
    mkdirSync(outsideDir, { recursive: true });
    mkdirSync(join(root, 'tmp-alias'), { recursive: true });
    symlinkSync(realParent, aliasParent, 'dir');

    const imgFile = join(wsDir, '01-editorial.png');
    const spacedFile = join(wsDir, 'my folder', 'a.png');
    const otherFile = join(otherWsDir, 'secret.png');
    const outsideFile = join(outsideDir, 'secret.txt');
    writeFileSync(imgFile, Buffer.from([0x89, 0x50, 0x4e, 0x47]));
    writeFileSync(spacedFile, Buffer.from([0x89, 0x50, 0x4e, 0x47]));
    writeFileSync(otherFile, 'OTHER_EPHEM_SECRET', 'utf8');
    writeFileSync(outsideFile, 'OUTSIDE_SECRET', 'utf8');
    symlinkSync(outsideDir, join(wsDir, 'escape-link'), 'dir');

    const aliasedWsDir = join(aliasParent, 'ephem-50182c10-a5f3-4a4a-b0d3-ed9b9efce550');
    const aliasedImg = join(aliasedWsDir, '01-editorial.png');
    const aliasedSpaced = join(aliasedWsDir, 'my folder', 'a.png');

    // 1. Real base + symlinked-parent absolute path inside workspace -> allowed
    const res1 = assertContainedWorkspacePath(realpathSync(wsDir), aliasedImg);
    assert.equal(res1.realBase, realpathSync(wsDir));
    assert.equal(res1.fullPath, realpathSync(imgFile));

    // 2. Symlinked base + canonical absolute path inside workspace -> allowed
    const res2 = assertContainedWorkspacePath(aliasedWsDir, realpathSync(imgFile));
    assert.equal(res2.fullPath, realpathSync(imgFile));

    // 3. Symlinked-parent absolute path with spaces -> allowed
    const res3 = assertContainedWorkspacePath(realpathSync(wsDir), aliasedSpaced);
    assert.equal(res3.fullPath, realpathSync(spacedFile));

    // 4. Negative security checks: sibling ephemeral dir, .. traversal, internal escape symlink, /etc/passwd -> ALL 403
    assert.throws(
      () => assertContainedWorkspacePath(realpathSync(wsDir), join(aliasParent, 'ephem-other-session', 'secret.png')),
      (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
    );
    assert.throws(
      () => assertContainedWorkspacePath(realpathSync(wsDir), join(aliasedWsDir, '..', 'ephem-other-session', 'secret.png')),
      (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
    );
    assert.throws(
      () => assertContainedWorkspacePath(realpathSync(wsDir), join(aliasedWsDir, 'escape-link', 'secret.txt')),
      (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
    );
    assert.throws(
      () => assertContainedWorkspacePath(realpathSync(wsDir), outsideFile),
      (err) => err?.status === 403 && err?.code === 'gbridge/path_outside_workspace',
    );

    // 5. On macOS where /tmp -> /private/tmp, also verify real /tmp <-> /private/tmp equivalence
    if (process.platform === 'darwin' && realpathSync('/tmp') === '/private/tmp') {
      const macDir = mkdtempSync('/tmp/gb-mac-alias-');
      try {
        const macImg = join(macDir, '01-editorial.png');
        writeFileSync(macImg, Buffer.from([0x89, 0x50, 0x4e, 0x47]));
        const realMacDir = realpathSync(macDir);
        const macRes = assertContainedWorkspacePath(realMacDir, macImg);
        assert.equal(macRes.fullPath, realpathSync(macImg));
      } finally {
        rmSync(macDir, { recursive: true, force: true });
      }
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('workspace HTTP /files/read serves binary image for symlink-aliased absolute path and rejects out-of-workspace path with 403', async () => {
  const root = mkdtempSync(join(tmpdir(), 'gb-ws-alias-http-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-ws-alias-home-'));
  try {
    const realParent = join(root, 'private-tmp');
    const aliasParent = join(root, 'tmp-alias');
    const wsDir = join(realParent, 'ephem-123');
    const outsideDir = join(realParent, 'outside');
    mkdirSync(wsDir, { recursive: true });
    mkdirSync(outsideDir, { recursive: true });
    symlinkSync(realParent, aliasParent, 'dir');

    const pngBytes = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    writeFileSync(join(wsDir, '01-editorial.png'), pngBytes);
    writeFileSync(join(outsideDir, 'leak.png'), Buffer.from('NOPE', 'utf8'));
    symlinkSync(outsideDir, join(wsDir, 'bad-link'), 'dir');

    const wsId = 'ws-alias-http-1';
    const ctx = {
      get(key) {
        if (key === 'workspaceRegistry') {
          return {
            list: () => [{ id: wsId, path: realpathSync(wsDir), title: 'AliasTest', sessionIds: [] }],
          };
        }
        return null;
      },
      dshHome,
    };
    const core = createGbridgeCore(ctx, { bootId: 'boot-alias-http', dshHome });
    try {
      const aliasedImgPath = join(aliasParent, 'ephem-123', '01-editorial.png');
      const okRes = await invokeCoreHttp(
        core,
        'GET',
        `/workspaces/${wsId}/files/read?path=${encodeURIComponent(aliasedImgPath)}&binary=true`,
      );
      assert.equal(okRes.statusCode, 200);
      assert.deepEqual(okRes.buffer(), pngBytes);

      const escapedRes = await invokeCoreHttp(
        core,
        'GET',
        `/workspaces/${wsId}/files/read?path=${encodeURIComponent(join(aliasParent, 'outside', 'leak.png'))}&binary=true`,
      );
      assert.equal(escapedRes.statusCode, 403);
      assert.equal(escapedRes.json()?.error?.code, 'gbridge/path_outside_workspace');

      const symlinkEscapeRes = await invokeCoreHttp(
        core,
        'GET',
        `/workspaces/${wsId}/files/read?path=${encodeURIComponent(join(aliasParent, 'ephem-123', 'bad-link', 'leak.png'))}&binary=true`,
      );
      assert.equal(symlinkEscapeRes.statusCode, 403);
      assert.equal(symlinkEscapeRes.json()?.error?.code, 'gbridge/path_outside_workspace');
    } finally {
      core.dispose();
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  }
});
