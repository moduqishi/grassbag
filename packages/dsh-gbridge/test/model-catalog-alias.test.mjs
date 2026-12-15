import test from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';
import { GatewayAdapter } from '../lib/gateway.js';
import { createGbridgeCore } from '../lib/index.js';
import { modelCatalogEndpoint } from '../lib/model-catalog.js';
import { fetchModelsPayload, readCachedModelsPayload } from '../lib/domains/system.js';
import { GbridgeError } from '../lib/http-util.js';

const legacy = 'session/modelCatalog';
const modern = 'models/catalog';
const testCatalog = { groups: [{ id: 'fixture', models: [{ id: 'read-only-test' }] }] };

for (const endpoints of [[legacy], [modern], [legacy, modern]]) {
  test('model catalog selects the advertised DSH route: ' + endpoints.join(', '), async () => {
    const calls = [];
    const gateway = {
      has: name => endpoints.includes(name),
      call: async (name, args, { peer }) => { calls.push({ name, args, peer }); return testCatalog; },
    };
    const peer = { id: 'authorized-fixture' };
    const actual = await fetchModelsPayload({ gateway, peer });
    assert.deepEqual(actual.catalog, testCatalog);
    assert.deepEqual(calls, [{ name: endpoints.includes(modern) ? modern : legacy, args: {}, peer }]);
  });
}

test('an authorized empty catalog is not an unsupported endpoint', async () => {
  const calls = [];
  const catalog = { groups: [], routableProviders: [], failures: [] };
  const gateway = { has: key => [modern, legacy].includes(key), call: async key => { calls.push(key); return catalog; } };
  assert.deepEqual((await fetchModelsPayload({ gateway })).catalog, catalog);
  assert.deepEqual(calls, [modern]);
  assert.equal(modelCatalogEndpoint({ has: () => false }), null);
  await assert.rejects(fetchModelsPayload({ gateway: { has: () => false } }), { status: 501 });
});

test('model authorization and in-flight requests remain scoped to their own peer', async () => {
  const calls = [];
  const allowed = { id: 'allowed-fixture' }, denied = { id: 'denied-fixture' };
  const gateway = {
    has: key => [modern, legacy].includes(key),
    call: async (key, _, { peer }) => {
      calls.push({ key, peer });
      if (peer === denied) throw new GbridgeError(403, 'gbridge/forbidden', 'fixture denied');
      return testCatalog;
    },
  };
  const [good, bad] = await Promise.allSettled([
    fetchModelsPayload({ gateway, peer: allowed }), fetchModelsPayload({ gateway, peer: denied }),
  ]);
  assert.deepEqual(good.value?.catalog, testCatalog);
  assert.equal(bad.reason?.status, 403);
  assert.deepEqual(calls, [{ key: modern, peer: allowed }, { key: modern, peer: denied }]);
});


test('same-peer catalog reads still coalesce before any model change', async () => {
  const finish = Promise.withResolvers();
  let calls = 0;
  const gateway = {
    has: key => key === modern,
    call: async () => { calls++; await finish.promise; return testCatalog; },
  };
  const peer = { id: 'same-admitted-owner' };
  const a = fetchModelsPayload({ gateway, peer });
  const b = fetchModelsPayload({ gateway, peer });
  finish.resolve();
  assert.deepEqual((await a).catalog, testCatalog);
  assert.deepEqual((await b).catalog, testCatalog);
  assert.equal(calls, 1);
});

for (const endpoint of [legacy, modern]) {
  test('paired refresh does not reuse a pre-change model catalog: ' + endpoint, { timeout: 12000 }, async () => {
    const dir = await mkdtemp(join(tmpdir(), 'gb-catalog-refresh-'));
    const cache = join(dir, 'catalog.json');
    const previousCachePath = process.env.GBRIDGE_MODELS_CACHE_FILE;
    process.env.GBRIDGE_MODELS_CACHE_FILE = cache;
    const finishOld = Promise.withResolvers(), firstSeen = Promise.withResolvers();
    const peer = { id: 'owner-fixture', principal: { kind: 'owner' }, signal: new AbortController().signal };
    const catalog = id => ({ groups: [{ id: 'fixture', models: [{ id }] }] });
    const oldCatalog = catalog('before-desktop-edit');
    const newCatalog = catalog('after-desktop-edit');
    await writeFile(cache, JSON.stringify({ v: 1, catalog: oldCatalog }), 'utf8');
    let calls = 0;
    const dsh = {
      claimsEndpoint: name => name === endpoint,
      dispatchRpc: async (name, _params, _signal, authorized) => {
        assert.equal(name, endpoint);
        assert.equal(authorized, peer);
        if (++calls === 1) {
          firstSeen.resolve();
          await finishOld.promise;
          return { ok: true, value: oldCatalog };
        }
        return { ok: true, value: newCatalog };
      },
    };
    const ctx = {
      get: key => key === 'typertGateway' ? dsh : key === 'connection' ? { operator: peer } : undefined,
    };
    const gateway = new GatewayAdapter(ctx);
    const quiet = { warn() {}, info() {}, debug() {} };
    const core = createGbridgeCore(ctx, { gateway, dshHome: dir, isLocalAndroid: false, logger: quiet });
    const token = randomUUID();
    const server = createServer((req, res) => core.handleHttp(req, res, { mode: 'lan', bearerToken: token }));
    try {
      await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
      const url = 'http://127.0.0.1:' + server.address().port + '/gbridge/v1/models';
      const load = async () => {
        const response = await fetch(url, {
          signal: AbortSignal.timeout(4000),
          headers: { authorization: 'Bearer ' + token },
        });
        return { status: response.status, payload: await response.json() };
      };
      assert.deepEqual(readCachedModelsPayload({ gateway })?.catalog, oldCatalog);
      const pending = load();
      pending.catch(() => {});
      await firstSeen.promise;

      // Reuse the actual bridge event mapper and public paired HTTP admission.
      // This is an isolated provider change, not a write to DSH user settings.
      core.hub._handleHostEventFrame({
        type: 'emit', event: 'llm/adapters-updated', args: [],
      });
      assert.equal(readCachedModelsPayload({ gateway }), null, 'bootstrap must not reload an invalidated disk snapshot');
      const fresh = await load();
      assert.equal(calls, 2, 'new request reaches the public catalog without waiting for a previous generation');
      assert.equal(fresh.status, 200);
      assert.deepEqual(fresh.payload.catalog, newCatalog);

      finishOld.resolve();
      const late = await pending;
      assert.equal(late.status, 409);
      assert.equal(late.payload.error.code, 'gbridge/model_catalog_changed');
      assert.deepEqual(readCachedModelsPayload({ gateway })?.catalog, newCatalog);
      const deadline = Date.now() + 2000;
      let onDisk;
      do {
        onDisk = JSON.parse(await readFile(cache, 'utf8')).catalog;
        if (onDisk.groups[0].models[0].id === newCatalog.groups[0].models[0].id) break;
        await wait(10);
      } while (Date.now() < deadline);
      assert.deepEqual(onDisk, newCatalog, 'late response must not replace a new durable cache');
    } finally {
      finishOld.resolve();
      server.closeAllConnections();
      await new Promise(resolve => server.close(resolve));
      await core.dispose();
      if (previousCachePath === undefined) delete process.env.GBRIDGE_MODELS_CACHE_FILE;
      else process.env.GBRIDGE_MODELS_CACHE_FILE = previousCachePath;
      await rm(dir, { recursive: true, force: true });
    }
  });
}
