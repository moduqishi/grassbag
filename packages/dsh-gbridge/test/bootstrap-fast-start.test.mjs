import test from 'node:test';
import assert from 'node:assert/strict';

import { registerMetaDomain } from '../lib/domains/meta.js';
import { registerSystemDomain } from '../lib/domains/system.js';

function createMiniRouter() {
  const routes = [];
  return {
    get(pattern, handler) { routes.push({ method: 'GET', pattern, handler }); },
    post(pattern, handler) { routes.push({ method: 'POST', pattern, handler }); },
    put(pattern, handler) { routes.push({ method: 'PUT', pattern, handler }); },
    patch(pattern, handler) { routes.push({ method: 'PATCH', pattern, handler }); },
    delete(pattern, handler) { routes.push({ method: 'DELETE', pattern, handler }); },
    find(method, pattern) {
      return routes.find((r) => r.method === method && r.pattern === pattern);
    },
  };
}

function createFakeRes() {
  return {
    statusCode: 0,
    headers: {},
    body: null,
    writeHead(status, headers = {}) {
      this.statusCode = status;
      this.headers = headers;
    },
    end(payload) {
      this.body = payload;
    },
  };
}

test('GET /bootstrap fetches session/list ONCE, skips remote account profile/balance, and reports clientModulesMounted', async () => {
  const router = createMiniRouter();
  const calls = [];
  const endpoints = new Set([
    'session/list',
    'session/prompt',
    'session/modelCatalog',
    'llm/listProviders',
    'llm/listConfigurableProviders',
    'account/getState',
    'account/getProfile',
    'account/getBalance',
  ]);
  const gateway = {
    has: (ep) => endpoints.has(ep),
    listEndpoints: () => [...endpoints],
    call: async (ep, args) => {
      calls.push(ep);
      if (ep === 'session/list') {
        return [
          { sessionId: 's1', title: 'Hello', cwd: '/root/workspace', updatedAt: 1000 },
        ];
      }
      if (ep === 'session/modelCatalog') {
        return { groups: [{ id: 'deepseek-official', name: 'DeepSeek', models: [{ id: 'deepseek-chat', name: 'DeepSeek' }] }] };
      }
      if (ep === 'account/getState') {
        return { phase: 'signed-in', accountId: 'u1' };
      }
      if (ep === 'account/getProfile' || ep === 'account/getBalance') {
        throw new Error('Remote internet account RPC must NOT be called during /bootstrap!');
      }
      return [];
    },
  };
  const ctx = {
    get: (name) => {
      if (name === 'webServer') return { port: 13080 };
      if (name === 'workspaceRegistry') {
        return {
          list: () => [{ id: 'ws1', path: '/root/workspace', title: 'workspace', sessionIds: ['s1'] }],
          archivedSessionIds: [],
          pinnedSessionIds: ['s1'],
        };
      }
      return undefined; // clientModules NOT mounted (slim Android mode)
    },
  };
  const hub = { clients: new Set(), pendingInteractions: new Map(), upstreamStreams: new Map() };
  const sdui = { register() {}, listSurfaces: () => [] };

  registerMetaDomain(router, {
    ctx,
    gateway,
    hub,
    sdui,
    bridgeVersion: '0.2.0',
    bootId: 'boot-test',
    phoneState: { active: true },
    isLocalAndroid: true,
  });

  const route = router.find('GET', '/bootstrap');
  assert.ok(route);
  const res = createFakeRes();
  await route.handler({}, res, { searchParams: new URLSearchParams('includeArchived=true'), peer: null, mode: 'uds' });

  assert.equal(res.statusCode, 200);
  const body = JSON.parse(res.body);
  assert.equal(body.v, 1);
  assert.equal(body.sessionsOk, true);
  assert.equal(body.modelsOk, true);
  assert.equal(body.sessions.length, 1);
  assert.equal(body.sessions[0].workspaceId, 'ws1');
  assert.equal(body.sessions[0].pinned, true);
  assert.equal(body.workspaces.length, 1);
  assert.equal(body.account?.fast, true);
  assert.equal(body.account?.state?.phase, 'signed-in');
  assert.equal(body.capabilities?.domains?.webTicket?.clientModulesMounted, false);

  // Must invoke `session/list` ONLY ONCE (shared across sessions + workspaces) and NEVER hit remote profile/balance!
  assert.equal(calls.filter((c) => c === 'session/list').length, 1);
  assert.equal(calls.includes('account/getProfile'), false);
  assert.equal(calls.includes('account/getBalance'), false);
});

test('GET /account?fast=1 returns local account/getState without remote profile/balance calls', async () => {
  const router = createMiniRouter();
  const calls = [];
  const gateway = {
    has: (ep) => ['account/getState', 'account/getProfile', 'account/getBalance'].includes(ep),
    call: async (ep) => {
      calls.push(ep);
      if (ep === 'account/getState') return { phase: 'signed-in' };
      if (ep === 'account/getProfile') return { email: 'a@b.c' };
      if (ep === 'account/getBalance') return { total: '10.00' };
      return null;
    },
  };
  registerSystemDomain(router, { ctx: { get: () => undefined }, gateway });
  const route = router.find('GET', '/account');
  assert.ok(route);

  const fastRes = createFakeRes();
  await route.handler({}, fastRes, { searchParams: new URLSearchParams('fast=1'), peer: null });
  assert.equal(fastRes.statusCode, 200);
  const fastBody = JSON.parse(fastRes.body);
  assert.equal(fastBody.fast, true);
  assert.equal(fastBody.state?.phase, 'signed-in');
  assert.equal(fastBody.profile, null);
  assert.equal(fastBody.balance, null);
  assert.deepEqual(calls, ['account/getState']);

  calls.length = 0;
  const fullRes = createFakeRes();
  await route.handler({}, fullRes, { searchParams: new URLSearchParams(), peer: null });
  assert.equal(fullRes.statusCode, 200);
  const fullBody = JSON.parse(fullRes.body);
  assert.equal(fullBody.profile?.email, 'a@b.c');
  assert.equal(fullBody.balance?.total, '10.00');
  assert.equal(calls.includes('account/getProfile'), true);
  assert.equal(calls.includes('account/getBalance'), true);
});

test('GET /bootstrap never stalls on slow public-internet session/modelCatalog and publishes models.changed after warmup', async () => {
  const prevBudget = process.env.GBRIDGE_BOOTSTRAP_MODELS_BUDGET_MS;
  process.env.GBRIDGE_BOOTSTRAP_MODELS_BUDGET_MS = '40';
  try {
    const router = createMiniRouter();
    let resolveSlowModels = null;
    const published = [];
    const gateway = {
      has: (ep) => ['session/list', 'session/modelCatalog', 'account/getState'].includes(ep),
      listEndpoints: () => ['session/list', 'session/modelCatalog', 'account/getState'],
      call: async (ep) => {
        if (ep === 'session/list') return [{ sessionId: 's1', title: 'Fast', cwd: '/root/workspace' }];
        if (ep === 'account/getState') return { phase: 'signed-in' };
        if (ep === 'session/modelCatalog') {
          return new Promise((resolve) => { resolveSlowModels = resolve; });
        }
        return null;
      },
    };
    const ctx = { get: () => undefined, logger: { debug() {}, warn() {} } };
    const hub = {
      clients: new Set(),
      pendingInteractions: new Map(),
      upstreamStreams: new Map(),
      publish(ch, ev, data) { published.push({ ch, ev, data }); },
    };
    const sdui = { register() {}, listSurfaces: () => [] };
    registerMetaDomain(router, {
      ctx,
      gateway,
      hub,
      sdui,
      bridgeVersion: '0.2.0',
      bootId: 'boot-slow-models',
      phoneState: { active: true },
      isLocalAndroid: false,
    });

    const route = router.find('GET', '/bootstrap');
    const t0 = Date.now();
    const res = createFakeRes();
    await route.handler({}, res, { searchParams: new URLSearchParams(), peer: null, mode: 'uds' });
    const elapsed = Date.now() - t0;

    assert.equal(res.statusCode, 200);
    assert.ok(elapsed < 400, `expected /bootstrap to return briskly without waiting on slow models, took ${elapsed}ms`);
    const body = JSON.parse(res.body);
    assert.equal(body.sessionsOk, true);
    assert.equal(body.sessions.length, 1);
    assert.equal(body.modelsDeferred, true);

    // Once background HTTPS finishes, hub publishes `models.changed` and cache is populated for subsequent calls!
    resolveSlowModels({ groups: [{ id: 'deepseek', models: [{ id: 'deepseek-chat' }] }] });
    await new Promise((r) => setTimeout(r, 15));
    assert.ok(published.some((p) => p.ev === 'models.changed'));
  } finally {
    if (prevBudget === undefined) delete process.env.GBRIDGE_BOOTSTRAP_MODELS_BUDGET_MS;
    else process.env.GBRIDGE_BOOTSTRAP_MODELS_BUDGET_MS = prevBudget;
  }
});
