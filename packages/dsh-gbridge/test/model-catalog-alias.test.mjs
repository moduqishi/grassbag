import test from 'node:test';
import assert from 'node:assert/strict';
import { modelCatalogEndpoint } from '../lib/model-catalog.js';
import { fetchModelsPayload } from '../lib/domains/system.js';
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
