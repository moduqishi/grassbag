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
