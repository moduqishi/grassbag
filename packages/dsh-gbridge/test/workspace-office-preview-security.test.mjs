import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { createGbridgeCore } from '../lib/index.js';

function makeMockRes() {
  const chunks = [];
  return {
    statusCode: 200,
    headers: {},
    bodyText: '',
    bodyBuf: Buffer.alloc(0),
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
      chunks.push(buf);
      this.bodyBuf = Buffer.concat(chunks);
      this.bodyText = this.bodyBuf.toString('utf8');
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

function makeTestCore({ dshHome, workspaces = [], endpoints = [] }) {
  const calls = [];
  const ownerPeer = { principal: { kind: 'owner' } };
  const ctx = {
    get(key) {
      if (key === 'workspaceRegistry') {
        return {
          list: () => workspaces,
          archivedSessionIds: [],
          pinnedSessionIds: [],
        };
      }
      if (key === 'typertGateway') {
        return {
          claimsEndpoint: (ep) => endpoints.includes(ep),
          collectSrcClaims: () => [...endpoints],
          operatorPeer: () => ownerPeer,
          async dispatchRpc(ep, payload) {
            calls.push({ ep, args: payload?.args });
            if (ep === 'officeKit/render' || ep === 'officeToPdf/render') {
              return { ok: true, value: Buffer.from('%PDF-1.7\n%mock', 'utf8') };
            }
            if (ep === 'workspace/create') {
              return {
                ok: true,
                value: {
                  workspace: {
                    workspaceId: 'ws-created-1',
                    path: payload?.args?.path ?? '/tmp/ws',
                    title: 'Default',
                  },
                },
              };
            }
            if (ep === 'directoryPicker/createDirectory') {
              return { ok: true, value: { created: true } };
            }
            return { ok: true, value: { ok: true } };
          },
        };
      }
      if (key === 'connection') {
        return { browserPeer: ownerPeer };
      }
      return undefined;
    },
  };
  const core = createGbridgeCore(ctx, { dshHome, token: 'test-tok' });
  return { core, calls };
}

test('POST /workspaces/:id/files/office-preview prevents body scope override and strips unknown fields', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-office-sec-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-office-home-'));
  t.after(() => {
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  });

  const wsA = realpathSync(mkdirSync(join(root, 'ws-a'), { recursive: true }) || join(root, 'ws-a'));
  const wsB = realpathSync(mkdirSync(join(root, 'ws-b'), { recursive: true }) || join(root, 'ws-b'));
  mkdirSync(join(wsA, 'docs'), { recursive: true });
  writeFileSync(join(wsA, 'docs', 'report.docx'), 'mock-docx');

  const { core, calls } = makeTestCore({
    dshHome,
    workspaces: [
      { id: 'ws-a', path: wsA, title: 'Workspace A', sessionIds: ['sess-a'] },
      { id: 'ws-b', path: wsB, title: 'Workspace B', sessionIds: ['sess-b'] },
    ],
    endpoints: ['officeKit/render'],
  });
  t.after(() => core.dispose?.());

  const res = await invokeCoreHttp(core, 'POST', '/workspaces/ws-a/files/office-preview', {
    body: {
      path: 'docs/report.docx',
      priority: 'background',
      format: 'pdf',
      page: 2,
      // Attempt to hijack scope and inject unexpected RPC fields:
      workspaceId: 'ws-b',
      workspaceFileScopeId: 'sess-b',
      sessionId: 'sess-b',
      injectedFlag: true,
      evilNested: { override: 'yes' },
    },
  });

  assert.equal(res.statusCode, 200);
  assert.equal(res.headers['content-type'], 'application/pdf');
  assert.equal(calls.length, 1);
  assert.equal(calls[0].ep, 'officeKit/render');
  assert.deepEqual(calls[0].args, {
    workspaceFileScopeId: 'sess-a',
    workspaceId: 'ws-a',
    priority: 'background',
    path: 'docs/report.docx',
    format: 'pdf',
    page: 2,
  });
});

test('POST /workspaces/:id/files/office-preview rejects path traversal, outside paths, escaping symlinks, and invalid path types', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-office-trav-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-office-trav-home-'));
  t.after(() => {
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  });

  const wsDir = realpathSync(mkdirSync(join(root, 'ws-a'), { recursive: true }) || join(root, 'ws-a'));
  const outsideDir = realpathSync(mkdirSync(join(root, 'outside-secret'), { recursive: true }) || join(root, 'outside-secret'));
  const outsideFile = join(outsideDir, 'secret.docx');
  writeFileSync(outsideFile, 'top-secret');
  symlinkSync(outsideFile, join(wsDir, 'escape-link.docx'));

  const { core, calls } = makeTestCore({
    dshHome,
    workspaces: [
      { id: 'ws-a', path: wsDir, title: 'Workspace A', sessionIds: ['sess-a'] },
      { id: 'ws-virtual', path: '', title: 'Virtual WS', sessionIds: ['sess-v'] },
    ],
    endpoints: ['officeToPdf/render'],
  });
  t.after(() => core.dispose?.());

  const traversalCases = [
    { label: 'body.path ../', url: '/workspaces/ws-a/files/office-preview', body: { path: '../outside-secret/secret.docx' } },
    { label: 'body.filePath ../', url: '/workspaces/ws-a/files/office-preview', body: { filePath: 'sub/../../outside-secret/secret.docx' } },
    { label: 'query path ../', url: `/workspaces/ws-a/files/office-preview?path=${encodeURIComponent('../outside-secret/secret.docx')}`, body: {} },
    { label: 'absolute outside path', url: '/workspaces/ws-a/files/office-preview', body: { path: outsideFile } },
    { label: 'escaping symlink', url: '/workspaces/ws-a/files/office-preview', body: { path: 'escape-link.docx' } },
    { label: 'virtual workspace ../', url: '/workspaces/ws-virtual/files/office-preview', body: { path: '../secret.docx' } },
  ];

  for (const tc of traversalCases) {
    const res = await invokeCoreHttp(core, 'POST', tc.url, { body: tc.body });
    assert.equal(res.statusCode, 403, `expected 403 for ${tc.label}, got ${res.statusCode}`);
    assert.equal(res.json().error.code, 'gbridge/path_outside_workspace', `wrong code for ${tc.label}`);
  }

  for (const badBody of [{ path: 123 }, { path: ['../x'] }, { filePath: { a: 1 } }]) {
    const res = await invokeCoreHttp(core, 'POST', '/workspaces/ws-a/files/office-preview', { body: badBody });
    assert.equal(res.statusCode, 400);
    assert.equal(res.json().error.code, 'gbridge/validation_error');
  }

  assert.equal(calls.length, 0, 'gateway RPC must never be called for rejected paths');
});

test('POST /workspaces forwards only allowlisted fields to workspace/create', async (t) => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-ws-create-home-'));
  t.after(() => rmSync(dshHome, { recursive: true, force: true }));

  const { core, calls } = makeTestCore({
    dshHome,
    endpoints: ['workspace/create', 'workspace/rename'],
  });
  t.after(() => core.dispose?.());

  const res = await invokeCoreHttp(core, 'POST', '/workspaces', {
    body: {
      path: '/tmp/my-project',
      name: 'My Project',
      attachMatchingSessions: false,
      workspaceId: 'ws-forged',
      sessionIds: ['sess-forged'],
      injectedKey: 'should-not-pass',
    },
  });

  assert.equal(res.statusCode, 201);
  const createCall = calls.find((c) => c.ep === 'workspace/create');
  assert.ok(createCall, 'expected workspace/create RPC call');
  assert.deepEqual(createCall.args, {
    path: '/tmp/my-project',
    title: 'My Project',
  });
});

test('POST /fs/mkdir forwards only allowlisted fields to directoryPicker/createDirectory', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-mkdir-sec-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-mkdir-home-'));
  t.after(() => {
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  });

  const wsDir = realpathSync(mkdirSync(join(root, 'ws-dir'), { recursive: true }) || join(root, 'ws-dir'));
  const { core, calls } = makeTestCore({
    dshHome,
    workspaces: [{ id: 'ws-1', path: wsDir, title: 'WS 1', sessionIds: [] }],
    endpoints: ['directoryPicker/createDirectory'],
  });
  t.after(() => core.dispose?.());

  const res = await invokeCoreHttp(core, 'POST', '/fs/mkdir', {
    body: {
      path: wsDir,
      name: 'child-folder',
      workspaceId: 'ws-forged',
      recursive: false,
      injectedKey: 'nope',
    },
  });

  assert.equal(res.statusCode, 201);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].ep, 'directoryPicker/createDirectory');
  assert.deepEqual(calls[0].args, {
    path: wsDir,
    name: 'child-folder',
  });

  const badRes = await invokeCoreHttp(core, 'POST', '/fs/mkdir', {
    body: { path: { evil: true }, name: 'x' },
  });
  assert.equal(badRes.statusCode, 400);
  assert.equal(badRes.json().error.code, 'gbridge/validation_error');
});
