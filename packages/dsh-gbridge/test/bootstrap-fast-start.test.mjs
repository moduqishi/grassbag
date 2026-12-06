import test from 'node:test';
import assert from 'node:assert/strict';

import { buildCapabilities, registerMetaDomain } from '../lib/domains/meta.js';
import { fetchModelsPayload, registerSystemDomain } from '../lib/domains/system.js';
import { registerWorkspaceDomain } from '../lib/domains/workspace.js';
import { GatewayAdapter } from '../lib/gateway.js';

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

test('GET /bootstrap SWR serves warm cached models fast, suppresses unchanged models.changed, and publishes on real diff', async () => {
  const prevHome = process.env.DSH_HOME;
  const fs = await import('node:fs');
  const os = await import('node:os');
  const path = await import('node:path');
  const tmpHome = fs.mkdtempSync(path.join(os.tmpdir(), 'gbridge-swr-models-'));
  process.env.DSH_HOME = tmpHome;
  try {
    // Seed populated disk cache as produced by a previous session
    const cachedModels = {
      v: 1,
      savedAt: Date.now(),
      catalog: {
        groups: [{ id: 'deepseek-official', name: 'DeepSeek', models: [{ id: 'deepseek-chat', name: 'DeepSeek' }] }],
      },
      providers: [],
      configurable: [],
    };
    fs.writeFileSync(path.join(tmpHome, '.gbridge-models-cache.json'), JSON.stringify(cachedModels));

    const router = createMiniRouter();
    let resolveLiveModels = null;
    const published = [];
    const gateway = {
      has: (ep) => ['session/list', 'session/modelCatalog', 'account/getState'].includes(ep),
      listEndpoints: () => ['session/list', 'session/modelCatalog', 'account/getState'],
      call: async (ep) => {
        if (ep === 'session/list') return [{ sessionId: 's1', title: 'Warm', cwd: '/root/workspace' }];
        if (ep === 'account/getState') return { phase: 'signed-in' };
        if (ep === 'session/modelCatalog') {
          return new Promise((resolve) => { resolveLiveModels = resolve; });
        }
        return [];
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
      bootId: 'boot-swr-1',
      phoneState: { active: true },
      isLocalAndroid: true,
    });

    const route = router.find('GET', '/bootstrap');
    const t0 = Date.now();
    const res1 = createFakeRes();
    await route.handler({}, res1, { searchParams: new URLSearchParams(), peer: null, mode: 'uds' });
    const elapsed1 = Date.now() - t0;

    assert.equal(res1.statusCode, 200);
    assert.ok(elapsed1 < 250, `expected SWR /bootstrap to return in ~20ms, took ${elapsed1}ms`);
    const body1 = JSON.parse(res1.body);
    assert.equal(body1.modelsOk, true);
    assert.notEqual(body1.modelsDeferred, true);
    assert.equal(body1.models?.catalog?.groups?.[0]?.id, 'deepseek-official');

    // Live refresh resolves with identical catalog -> must NOT spam `models.changed`!
    resolveLiveModels({
      groups: [{ id: 'deepseek-official', name: 'DeepSeek', models: [{ id: 'deepseek-chat', name: 'DeepSeek' }] }],
    });
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(published.filter((p) => p.ev === 'models.changed').length, 0);

    // Second /bootstrap where live refresh actually adds a new model -> MUST publish `models.changed`!
    resolveLiveModels = null;
    const res2 = createFakeRes();
    await route.handler({}, res2, { searchParams: new URLSearchParams(), peer: null, mode: 'uds' });
    assert.equal(res2.statusCode, 200);
    resolveLiveModels({
      groups: [{
        id: 'deepseek-official',
        name: 'DeepSeek',
        models: [
          { id: 'deepseek-chat', name: 'DeepSeek' },
          { id: 'deepseek-reasoner', name: 'DeepSeek R1' },
        ],
      }],
    });
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(published.filter((p) => p.ev === 'models.changed').length, 1);
  } finally {
    if (prevHome === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = prevHome;
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }
});

test('GET /plugins/client-modules awaits async client-UI enrichment without TypeError', async () => {
  const router = createMiniRouter();
  const gateway = {
    has: (ep) => ep === 'pluginManager/listBundles',
    call: async (ep) => {
      if (ep === 'pluginManager/listBundles') {
        return [
          { name: '@deepseek-ai/dsh-demo-ui', enabled: true, official: true, meta: { title: 'Demo UI' } },
        ];
      }
      return [];
    },
  };
  const sdui = {
    listSurfaces: () => [{ id: 'demo.surface', pluginName: '@deepseek-ai/dsh-demo-ui' }],
  };
  registerSystemDomain(router, {
    ctx: { get: () => undefined },
    gateway,
    sdui,
    isLocalAndroid: true,
  });

  const route = router.find('GET', '/plugins/client-modules');
  assert.ok(route);
  const res = createFakeRes();
  await route.handler({}, res, { searchParams: new URLSearchParams(), peer: null });
  assert.equal(res.statusCode, 200);
  const body = JSON.parse(res.body);
  assert.equal(body.v, 1);
  assert.ok(Array.isArray(body.plugins));
  assert.equal(body.plugins.length, 1);
  assert.equal(body.plugins[0].name, '@deepseek-ai/dsh-demo-ui');
  assert.deepEqual(body.plugins[0].sduiViewIds, ['demo.surface']);
});

test('GET /jobs cold-boot fast-path returns [] immediately when 0 live agents exist without waking dormant sessions', async () => {
  const router = createMiniRouter();
  const rpcCalls = [];
  const gateway = {
    has: (ep) => ep === 'job/list' || ep === 'session/list',
    call: async (ep) => {
      rpcCalls.push(ep);
      return [{ sessionId: 'dormant-1' }];
    },
    openStream: async function* (ep) {
      rpcCalls.push(`stream:${ep}`);
      yield { jobs: [] };
    },
  };
  const ctx = {
    get: (name) => {
      // Simulate live `agents` registry with 0 active in-memory sessions on cold boot
      if (name === 'agents') return new Map();
      return undefined;
    },
  };
  registerWorkspaceDomain(router, { ctx, gateway, isLocalAndroid: true });

  const route = router.find('GET', '/jobs');
  assert.ok(route);
  const res = createFakeRes();
  await route.handler({}, res, { searchParams: new URLSearchParams(), peer: null });
  assert.equal(res.statusCode, 200);
  const body = JSON.parse(res.body);
  assert.deepEqual(body.jobs, []);
  assert.deepEqual(rpcCalls, [], 'cold-boot GET /jobs must not wake dormant sessions via session/list or job/list');
});

test('fetchModelsPayload rejection NEVER emits unhandledRejection (prevents DSH fatal load failure exit 1)', async () => {
  const unhandled = [];
  const onUnhandled = (reason) => unhandled.push(reason);
  process.on('unhandledRejection', onUnhandled);
  try {
    let attempt = 0;
    const gateway = {
      has: (ep) => ep === 'session/modelCatalog',
      call: async (ep) => {
        attempt += 1;
        if (attempt === 1) {
          throw new Error(`simulated ${ep} failure`);
        }
        return { groups: [{ id: 'deepseek', name: 'DeepSeek', models: [{ id: 'deepseek-chat', name: 'DeepSeek' }] }] };
      },
    };
    await assert.rejects(
      () => fetchModelsPayload({ gateway, peer: null, isLocalAndroid: false }),
      /simulated session\/modelCatalog failure/,
    );
    // Flush macrotask & microtask queues so Node would fire any detached `.finally()` unhandledRejection.
    await new Promise((resolve) => setTimeout(resolve, 25));
    assert.equal(unhandled.length, 0, `unexpected unhandledRejection(s): ${unhandled.map(String).join('; ')}`);

    // In-flight entry must have been cleaned up on rejection so the next call succeeds cleanly!
    const recovered = await fetchModelsPayload({ gateway, peer: null, isLocalAndroid: false });
    assert.equal(recovered.catalog.groups[0].id, 'deepseek');
  } finally {
    process.off('unhandledRejection', onUnhandled);
  }
});

test('GatewayAdapter waits for async connection Peer mount (DSH 0.2.x assertPeerLive) and gates capabilities.peerReady', async () => {
  const connectionCallbacks = [];
  let mountedConnection = undefined;
  const mockGatewayService = {
    claimsEndpoint: (ep) => ep === 'session/list' || ep === 'session/prompt' || ep === 'session/modelCatalog',
    dispatchRpc: async (ep, _payload, _signal, peer) => {
      // Exact DSH 0.2.2-rc.5 `assertPeerLive(peer)` behavior: crashes if `peer` is undefined!
      if (peer.signal.aborted) {
        return { ok: false, error: { code: 'gateway/peer-disposed', message: 'disposed' } };
      }
      return { ok: true, value: { groups: [{ id: 'deepseek', models: [] }] } };
    },
  };
  const ctx = {
    get: (name) => {
      if (name === 'typertGateway') return mockGatewayService;
      if (name === 'connection') return mountedConnection;
      return undefined;
    },
    inject: (deps, cb) => {
      if (deps.includes('connection')) {
        if (mountedConnection) {
          cb({ connection: mountedConnection });
          return () => {};
        }
        connectionCallbacks.push(cb);
        return () => {
          const idx = connectionCallbacks.indexOf(cb);
          if (idx >= 0) connectionCallbacks.splice(idx, 1);
        };
      }
      return () => {};
    },
  };

  const adapter = new GatewayAdapter(ctx);
  try {
    // Before `client-connection` finishes `await BrowserAuth.create()`: peerReady must be FALSE!
    const earlyCaps = buildCapabilities({
      ctx,
      gateway: adapter,
      bridgeVersion: '0.2.1',
      bootId: 'boot-peer-race',
      phoneState: { active: true },
      isLocalAndroid: true,
    });
    assert.equal(adapter.peerReady, false);
    assert.equal(earlyCaps.peerReady, false);

    // Fire RPC before `connection` mounts; mount `connection` 35ms later -> must resolve cleanly!
    const callPromise = adapter.call('session/modelCatalog', {});
    setTimeout(() => {
      const ac = new AbortController();
      mountedConnection = { browserPeer: { id: 'owner-1', signal: ac.signal, principal: { kind: 'owner' } } };
      for (const cb of [...connectionCallbacks]) cb({ connection: mountedConnection });
    }, 35);

    const catalog = await callPromise;
    assert.equal(catalog.groups[0].id, 'deepseek');
    assert.equal(adapter.peerReady, true);

    const readyCaps = buildCapabilities({
      ctx,
      gateway: adapter,
      bridgeVersion: '0.2.1',
      bootId: 'boot-peer-race',
      phoneState: { active: true },
      isLocalAndroid: true,
    });
    assert.equal(readyCaps.peerReady, true);
  } finally {
    adapter.dispose();
  }
});

test('GatewayAdapter returns retryable 503 instead of passing undefined peer into assertPeerLive when connection never mounts', async () => {
  let dispatchInvoked = false;
  const ctx = {
    get: (name) => {
      if (name === 'typertGateway') {
        return {
          claimsEndpoint: (ep) => ep === 'session/modelCatalog',
          dispatchRpc: async () => {
            dispatchInvoked = true;
            return { ok: true, value: {} };
          },
        };
      }
      return undefined;
    },
    inject: () => () => {},
  };
  const adapter = new GatewayAdapter(ctx);
  try {
    const ac = new AbortController();
    setTimeout(() => ac.abort(), 30);
    await assert.rejects(
      () => adapter.call('session/modelCatalog', {}, { signal: ac.signal }),
      (err) => err?.status === 503 && err?.code === 'gbridge/gateway_unavailable' && err?.retryable === true,
    );
    assert.equal(dispatchInvoked, false, 'must never invoke dispatchRpc with undefined peer');
  } finally {
    adapter.dispose();
  }
});
