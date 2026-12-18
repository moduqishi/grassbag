import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { createGbridgeCore } from '../lib/index.js';
import { isBrowseTargetPermitted } from '../lib/domains/workspace.js';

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

function makeTestCore({ dshHome, workspaces = [], endpoints = ['terminal/create', 'schedule/edit', 'schedule/update'] }) {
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
            if (ep === 'terminal/create') {
              return { ok: true, value: { id: payload?.args?.request?.id ?? 'term-created', ...payload?.args?.request } };
            }
            return { ok: true, value: { ok: true, request: payload?.args?.request } };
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

test('isBrowseTargetPermitted blocks system prefixes even when a workspace lives under /private/var/folders or / is present', () => {
  const home = '/Users/alice';
  const tmpWs = '/private/var/folders/ab/cd/T/ws-demo';

  // Even if `/` (e.g. from a `/Volumes/Macintosh HD` symlink) AND a tmpdir workspace are in allowedRoots,
  // only the workspace itself may be browsed; sibling system directories under /private/var remain blocked.
  const rootsWithSlash = [home, '/Volumes', '/', tmpWs];
  assert.equal(isBrowseTargetPermitted('/', rootsWithSlash, home), false);
  assert.equal(isBrowseTargetPermitted('/etc', rootsWithSlash, home), false);
  assert.equal(isBrowseTargetPermitted('/etc/passwd', rootsWithSlash, home), false);
  assert.equal(isBrowseTargetPermitted('/private/etc', rootsWithSlash, home), false);
  assert.equal(isBrowseTargetPermitted('/private/var', rootsWithSlash, home), false);
  assert.equal(isBrowseTargetPermitted('/private/var/db', rootsWithSlash, home), false);
  assert.equal(isBrowseTargetPermitted('/private/var/root', rootsWithSlash, home), false);
  assert.equal(isBrowseTargetPermitted('/private/var/folders/ab/cd/T/other-ws', rootsWithSlash, home), false);
  assert.equal(isBrowseTargetPermitted('/System/Library', rootsWithSlash, home), false);
  assert.equal(isBrowseTargetPermitted(tmpWs, rootsWithSlash, home), true);
  assert.equal(isBrowseTargetPermitted(`${tmpWs}/src`, rootsWithSlash, home), true);

  // A parent directory like `/private` must not exempt blocked sub-prefixes `/private/var` or `/private/etc`.
  const rootsWithPrivate = [home, '/private'];
  assert.equal(isBrowseTargetPermitted('/private/var/db', rootsWithPrivate, home), false);
  assert.equal(isBrowseTargetPermitted('/private/etc/hosts', rootsWithPrivate, home), false);

  // Standard allowed roots: home, external volume, and explicit tmpdir workspace.
  const normalRoots = [home, '/Volumes', tmpWs];
  assert.equal(isBrowseTargetPermitted(`${home}/projects`, normalRoots, home), true);
  assert.equal(isBrowseTargetPermitted('/Volumes/External/repo', normalRoots, home), true);
  assert.equal(isBrowseTargetPermitted(`${tmpWs}/nested`, normalRoots, home), true);
  assert.equal(isBrowseTargetPermitted('/private/var/folders/ab/cd/T/other-ws', normalRoots, home), false);
  assert.equal(isBrowseTargetPermitted('/private/var', normalRoots, home), false);
  assert.equal(isBrowseTargetPermitted('/var/log', normalRoots, home), false);

  // A degenerate homeReal of `/` must not bypass system prefix checks.
  assert.equal(isBrowseTargetPermitted('/etc', ['/'], '/'), false);
  assert.equal(isBrowseTargetPermitted('/private/var/db', ['/'], '/'), false);

  // Empty target is always rejected.
  assert.equal(isBrowseTargetPermitted('', normalRoots, home), false);
});

test('GET /fs/browse permits registered workspace inside tmpdir while rejecting sibling/system dirs when / is registered', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-browse-sec-'));
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-browse-home-'));
  t.after(() => {
    rmSync(root, { recursive: true, force: true });
    rmSync(dshHome, { recursive: true, force: true });
  });
  const rawWsDir = join(root, 'allowed-ws');
  const rawSiblingDir = join(root, 'sibling-secret');
  mkdirSync(rawWsDir, { recursive: true });
  mkdirSync(rawSiblingDir, { recursive: true });
  const wsDir = realpathSync(rawWsDir);
  const siblingDir = realpathSync(rawSiblingDir);

  const { core } = makeTestCore({
    dshHome,
    workspaces: [
      { id: 'ws-root', path: '/', title: 'RootLink', sessionIds: [] },
      { id: 'ws-tmp', path: wsDir, title: 'TmpWs', sessionIds: [] },
    ],
    endpoints: [],
  });
  t.after(() => core.dispose?.());

  const okRes = await invokeCoreHttp(core, 'GET', `/fs/browse?path=${encodeURIComponent(wsDir)}`);
  assert.equal(okRes.statusCode, 200);

  const etcRes = await invokeCoreHttp(core, 'GET', `/fs/browse?path=${encodeURIComponent('/etc')}`);
  assert.equal(etcRes.statusCode, 403);
  assert.equal(etcRes.json().error.code, 'gbridge/path_outside_workspace');

  if (wsDir.startsWith('/private/var/')) {
    const siblingRes = await invokeCoreHttp(core, 'GET', `/fs/browse?path=${encodeURIComponent(siblingDir)}`);
    assert.equal(siblingRes.statusCode, 403);
    assert.equal(siblingRes.json().error.code, 'gbridge/path_outside_workspace');
  }
});

test('POST /terminals clamps cols/rows and validates object shape when body.request is provided', async (t) => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-term-val-'));
  t.after(() => rmSync(dshHome, { recursive: true, force: true }));
  const { core, calls } = makeTestCore({ dshHome });
  t.after(() => core.dispose?.());

  // Non-object body.request must fail with 400
  for (const badReq of [null, 'raw', 42, ['arr']]) {
    const res = await invokeCoreHttp(core, 'POST', '/terminals', {
      body: { sessionId: 's1', request: badReq },
    });
    assert.equal(res.statusCode, 400);
    assert.equal(res.json().error.code, 'gbridge/validation_error');
  }
  assert.equal(calls.length, 0);

  // Oversized cols/rows are clamped to 500 / 200
  const highRes = await invokeCoreHttp(core, 'POST', '/terminals', {
    body: { sessionId: 's1', request: { id: 't-high', cols: 99999, rows: 8888, shellPath: '/bin/zsh' } },
  });
  assert.equal(highRes.statusCode, 201);
  assert.deepEqual(calls.at(-1).args.request, {
    id: 't-high',
    cols: 500,
    rows: 200,
    shellPath: '/bin/zsh',
  });

  // Undersized cols/rows are clamped to 10 / 4
  const lowRes = await invokeCoreHttp(core, 'POST', '/terminals', {
    body: { sessionId: 's1', request: { id: 't-low', cols: 1, rows: -10 } },
  });
  assert.equal(lowRes.statusCode, 201);
  assert.equal(calls.at(-1).args.request.cols, 10);
  assert.equal(calls.at(-1).args.request.rows, 4);

  // Non-numeric / missing cols/rows fall back to 80 / 24 and auto-generate id
  const nanRes = await invokeCoreHttp(core, 'POST', '/terminals', {
    body: { sessionId: 's1', request: { cols: 'not-a-number', rows: null } },
  });
  assert.equal(nanRes.statusCode, 201);
  assert.equal(calls.at(-1).args.request.cols, 80);
  assert.equal(calls.at(-1).args.request.rows, 24);
  assert.ok(typeof calls.at(-1).args.request.id === 'string' && calls.at(-1).args.request.id.length > 0);
});

test('PATCH /schedules/:id validates body.request fields and enforces authoritative id', async (t) => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-sched-val-'));
  t.after(() => rmSync(dshHome, { recursive: true, force: true }));
  const { core, calls } = makeTestCore({ dshHome });
  t.after(() => core.dispose?.());

  const invalidBodies = [
    { request: null },
    { request: [] },
    { request: {} },
    { request: { action: 'drop_table' } },
    { request: { action: 'delete', expectedUpdatedAt: { bad: true } } },
    { request: { action: 'update' } },
    { request: { action: 'update', patch: null } },
    { request: { action: 'update', patch: [] } },
    { request: { action: 'update', patch: {} } },
    { request: { action: 'update', patch: { title: '   ' } } },
    { request: { action: 'update', patch: { title: 123 } } },
    { request: { action: 'update', patch: { prompt: '' } } },
    { request: { action: 'update', patch: { prompt: null } } },
    { request: { action: 'update', patch: { timing: {} } } },
    { request: { action: 'update', patch: { timing: 'every 5m' } } },
    { request: { action: 'update', patch: { target: null } } },
    { request: { action: 'update', patch: { target: { kind: '  ' } } } },
    { request: { action: 'update', patch: { active: 'yes' } } },
    { request: { action: 'update', patch: { enabled: 1 } } },
  ];
  for (const body of invalidBodies) {
    const res = await invokeCoreHttp(core, 'PATCH', '/schedules/sc-1', { body });
    assert.equal(res.statusCode, 400, `expected 400 for ${JSON.stringify(body)}`);
    assert.equal(res.json().error.code, 'gbridge/validation_error');
  }
  assert.equal(calls.length, 0);

  // Valid update trims & caps title to 120 chars, normalizes enabled -> active, and overrides id
  const longTitle = `  ${'A'.repeat(160)}  `;
  const okUpdate = await invokeCoreHttp(core, 'PATCH', '/schedules/sc-auth', {
    body: {
      request: {
        id: 'victim-id',
        action: 'update',
        expectedUpdatedAt: '2026-12-19T00:00:00Z',
        extraIgnored: 'nope',
        patch: {
          title: longTitle,
          prompt: '  Run audit  ',
          timing: { kind: 'every', every_seconds: 600 },
          target: { kind: 'new_once' },
          enabled: false,
        },
      },
    },
  });
  assert.equal(okUpdate.statusCode, 200);
  const sentUpdate = calls.at(-1).args.request;
  assert.equal(sentUpdate.id, 'sc-auth');
  assert.equal(sentUpdate.action, 'update');
  assert.equal(sentUpdate.expectedUpdatedAt, '2026-12-19T00:00:00Z');
  assert.equal(sentUpdate.extraIgnored, undefined);
  assert.equal(sentUpdate.patch.title.length, 120);
  assert.equal(sentUpdate.patch.prompt, 'Run audit');
  assert.deepEqual(sentUpdate.patch.timing, { kind: 'every', every_seconds: 600 });
  assert.deepEqual(sentUpdate.patch.target, { kind: 'new_once' });
  assert.equal(sentUpdate.patch.active, false);

  // Valid delete preserves authoritative id and strips unexpected top-level keys
  const okDelete = await invokeCoreHttp(core, 'PATCH', '/schedules/sc-del', {
    body: {
      request: {
        id: 'other-id',
        action: 'delete',
        expectedUpdatedAt: 1700000000,
        injected: true,
      },
    },
  });
  assert.equal(okDelete.statusCode, 200);
  assert.deepEqual(calls.at(-1).args.request, {
    id: 'sc-del',
    action: 'delete',
    expectedUpdatedAt: 1700000000,
  });
});
