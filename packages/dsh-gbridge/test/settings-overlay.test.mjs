import test from 'node:test';
import assert from 'node:assert/strict';
import { GatewayAdapter } from '../lib/gateway.js';

const detail = { ns: 'permission' };
const message = 'Configuration for "permission" is overridden by a home patch or command-line overlay';

for (const mode of ['dispatchRpc', 'invoke']) {
  test('settings overlay is a typed nonretryable rejection (' + mode + ')', async () => {
    const calls = [];
    const transport = {
      claimsEndpoint: (name) => name === 'settings/update',
      [mode](name) {
        calls.push(name);
        if (mode === 'invoke') throw Object.assign(new Error(message), { code: 'settings/rejected', details: detail });
        return { ok: false, error: { code: 'settings/rejected', message, details: detail } };
      },
    };
    const gateway = new GatewayAdapter({ get: (name) => name === 'typertGateway' ? transport : undefined });
    await assert.rejects(
      gateway.call('settings/update', { ns: 'permission', patch: { defaultPreset: 'read-only' } }, { peer: { id: 'fixture' } }),
      err => {
        assert.equal(err.status, 422);
        assert.equal(err.code, 'gbridge/settings_rejected');
        assert.equal(err.retryable, false);
        assert.equal(err.message, message);
        assert.deepEqual(err.details, { endpoint: 'settings/update', upstreamCode: 'settings/rejected', upstreamDetails: detail });
        return true;
      },
    );
    assert.equal(calls.length, 1);
  });
}

test('settings revision conflict still has separate 409 handling', async () => {
  const transport = {
    claimsEndpoint: () => true,
    dispatchRpc: () => ({ ok: false, error: { code: 'settings/conflict', message: 'revision conflict' } }),
  };
  const gateway = new GatewayAdapter({ get: (name) => name === 'typertGateway' ? transport : undefined });
  await assert.rejects(gateway.call('settings/update', {}, { peer: { id: 'fixture' } }),
    (err) => err.status === 409 && err.details.upstreamCode === 'settings/conflict');
});
