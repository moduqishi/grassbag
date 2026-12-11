import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { request as httpRequest } from 'node:http';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createGbridgeCore, startLanBridgeListener, PREFIX } from '../lib/index.js';
import { detectDshVersion } from '../lib/domains/meta.js';

function httpGet(port, path, headers = {}) {
  return new Promise((resolve, reject) => {
    const req = httpRequest({ host: '127.0.0.1', port, path, method: 'GET', headers }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        const body = Buffer.concat(chunks).toString('utf8');
        let json = null;
        try {
          json = JSON.parse(body);
        } catch {}
        resolve({ status: res.statusCode, headers: res.headers, body, json });
      });
    });
    req.on('error', reject);
    req.end();
  });
}

describe('meta /ping alias, desktop version detection, and SSE probe sanitization', () => {
  test('detectDshVersion reads clientModules.release.version on desktop', () => {
    const fakeCtx = {
      get(key) {
        if (key === 'clientModules') return { release: { version: '0.2.2-rc.5' } };
        return undefined;
      },
    };
    assert.equal(detectDshVersion(fakeCtx), '0.2.2-rc.5');
  });

  test('LAN bridge /gbridge/v1/ping works with Bearer auth and /plugins/events never fabricates version="desktop"', async (t) => {
    const dshHome = mkdtempSync(join(tmpdir(), 'gbridge-meta-ping-'));
    const prevDshHome = process.env.DSH_HOME;
    process.env.DSH_HOME = dshHome;

    const fakeCtx = {
      get: () => undefined,
      logger: { info: () => {}, warn: () => {}, debug: () => {} },
    };
    const core = createGbridgeCore(fakeCtx, {
      bootId: 'boot-meta-ping-1',
      logger: fakeCtx.logger,
      dshHome,
    });
    const listener = startLanBridgeListener(core, {
      host: '127.0.0.1',
      port: 0,
      surface: 'desktop',
      token: 'mac-autodiscovery-test-token-1234',
      logger: fakeCtx.logger,
    });

    t.after(async () => {
      await listener.dispose({ immediate: true });
      core.dispose();
      if (prevDshHome === undefined) delete process.env.DSH_HOME;
      else process.env.DSH_HOME = prevDshHome;
      rmSync(dshHome, { recursive: true, force: true });
    });

    const { port } = await listener.ready;
    assert.ok(port > 0);

    // 1) Unauthenticated /gbridge/v1/ping returns 401
    const unauth = await httpGet(port, `${PREFIX}/ping`);
    assert.equal(unauth.status, 401);

    // 2) Authenticated /gbridge/v1/ping returns 200 with ok: true
    const authed = await httpGet(port, `${PREFIX}/ping`, {
      authorization: 'Bearer mac-autodiscovery-test-token-1234',
    });
    assert.equal(authed.status, 200);
    assert.equal(authed.json?.ok, true);
    assert.equal(authed.json?.bridgeMode, 'lan');
    assert.notEqual(authed.json?.dshVersion, 'desktop');

    // 3) Public /plugins/events?probe=1 never fabricates "version":"desktop"
    const probe = await httpGet(port, '/plugins/events?probe=1');
    assert.equal(probe.status, 200);
    assert.equal(probe.body.includes('"version":"desktop"'), false);
    assert.equal(probe.body.includes('"hasGbridge":true'), true);
  });
});
