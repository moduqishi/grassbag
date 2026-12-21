import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { createServer } from 'node:http';

import { Router, sendError, sendJson } from '../lib/http-util.js';
import {
  isBlockedMarketOrRegistryHost,
  registerSystemDomain,
  validateHttpMarketUrl,
  validateHttpMarketUrlWithDns,
} from '../lib/domains/system.js';

async function startSystemServer({ gateway, ctx, dnsLookup, dnsLookupImpl, httpsRequestImpl }) {
  const router = new Router();
  registerSystemDomain(router, { ctx, gateway, dnsLookup, dnsLookupImpl, httpsRequestImpl });
  const peer = { id: 'p-r46-a1-npm-pin', signal: new AbortController().signal };
  const server = createServer(async (req, res) => {
    try {
      const u = new URL(req.url, 'http://127.0.0.1');
      const rel = u.pathname.replace(/^\/gbridge\/v1/, '') || '/';
      const matched = router.match(req.method, rel);
      if (matched.kind !== 'match') {
        sendJson(res, 404, { v: 1, error: { code: 'gbridge/not_found', message: 'not found' } });
        return;
      }
      await matched.route.handler(req, res, {
        params: matched.params,
        searchParams: u.searchParams,
        peer,
        mode: 'lan',
      });
    } catch (err) {
      sendError(res, err);
    }
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}/gbridge/v1`,
    close: () => new Promise((resolve) => {
      server.closeAllConnections?.();
      server.close(() => resolve());
    }),
  };
}

function createMockHttpsRequest({ statusCode = 200, headers = {}, chunks = [], error = null, onDestroy = null, keepOpen = false } = {}) {
  const req = new EventEmitter();
  req.destroyed = false;
  req.destroy = () => {
    req.destroyed = true;
    onDestroy?.('req');
  };
  req.end = () => {
    queueMicrotask(() => {
      if (error) {
        req.emit('error', error);
        return;
      }
      const res = new EventEmitter();
      res.statusCode = statusCode;
      res.headers = headers;
      res.complete = false;
      res.destroyed = false;
      res.pause = () => {};
      res.resume = () => {};
      res.destroy = () => {
        res.destroyed = true;
        onDestroy?.('res');
      };
      req.emit('response', res);
      if (keepOpen) return;
      queueMicrotask(() => {
        for (const chunk of chunks) {
          if (res.destroyed || req.destroyed) return;
          res.emit('data', Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
        }
        if (!res.destroyed && !req.destroyed) {
          res.complete = true;
          res.emit('end');
        }
      });
    });
  };
  return req;
}

// ---------------------------------------------------------------------------
// 1. IANA reserved IPv4 ranges & IPv6 mapped/translated/compatible/NAT64 parity
// ---------------------------------------------------------------------------
test('isBlockedMarketOrRegistryHost and validateHttpMarketUrl block IANA reserved IPv4 ranges and embedded IPv6 forms', async () => {
  const reservedIpv4 = [
    // 192.0.0.0/24 (IETF Protocol Assignments)
    '192.0.0.0',
    '192.0.0.1',
    '192.0.0.254',
    // 192.0.2.0/24 (TEST-NET-1)
    '192.0.2.1',
    '192.0.2.254',
    // 198.18.0.0/15 (Benchmarking)
    '198.18.0.1',
    '198.18.255.254',
    '198.19.0.1',
    '198.19.255.254',
    // 198.51.100.0/24 (TEST-NET-2)
    '198.51.100.1',
    '198.51.100.254',
    // 203.0.113.0/24 (TEST-NET-3)
    '203.0.113.1',
    '203.0.113.254',
  ];

  for (const ip of reservedIpv4) {
    assert.equal(isBlockedMarketOrRegistryHost(ip), true, `direct IPv4 ${ip} must be blocked`);
    assert.equal(isBlockedMarketOrRegistryHost(`[::ffff:${ip}]`), true, `IPv4-mapped ::ffff:${ip} must be blocked`);
    assert.equal(isBlockedMarketOrRegistryHost(`[::ffff:0:${ip}]`), true, `IPv4-translated ::ffff:0:${ip} must be blocked`);
    assert.equal(isBlockedMarketOrRegistryHost(`[::${ip}]`), true, `IPv4-compatible ::${ip} must be blocked`);
    assert.equal(isBlockedMarketOrRegistryHost(`[64:ff9b::${ip}]`), true, `NAT64 64:ff9b::${ip} must be blocked`);
    assert.equal(isBlockedMarketOrRegistryHost(`[64:ff9b:1::${ip}]`), true, `NAT64 local 64:ff9b:1::${ip} must be blocked`);

    assert.throws(
      () => validateHttpMarketUrl(`https://${ip}/index.json`),
      (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
      `validateHttpMarketUrl must reject ${ip}`,
    );
    assert.throws(
      () => validateHttpMarketUrl(`https://[::ffff:${ip}]/index.json`),
      (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
      `validateHttpMarketUrl must reject [::ffff:${ip}]`,
    );

    await assert.rejects(
      () => validateHttpMarketUrlWithDns('https://reserved.example.test/index.json', {
        lookup: async () => [{ address: ip, family: 4 }],
      }),
      (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
      `validateHttpMarketUrlWithDns must reject DNS resolving to ${ip}`,
    );
  }

  // Adjacent public IPs outside the 5 IANA reserved blocks remain allowed
  const adjacentPublic = [
    '192.0.1.1',
    '192.0.3.1',
    '198.17.255.254',
    '198.20.0.1',
    '198.51.99.254',
    '198.51.101.1',
    '203.0.112.254',
    '203.0.114.1',
    '[::ffff:1.1.1.1]',
  ];
  for (const host of adjacentPublic) {
    assert.equal(isBlockedMarketOrRegistryHost(host), false, `public boundary ${host} must remain allowed`);
  }
});

// ---------------------------------------------------------------------------
// 2. POST /plugins/market/search npm fallback: DNS pre-resolution + IP pinning
// ---------------------------------------------------------------------------
test('POST /plugins/market/search npm fallback pins validated IP, sets SNI/Host, and enforces pinned lookup callback', async (t) => {
  const gateway = { has: () => false, async call() { throw new Error('unused'); } };
  const ctx = { get: () => null, logger: { warn: () => {}, debug: () => {} } };

  const dnsCalls = [];
  const httpsCalls = [];
  const dnsLookupImpl = async (host, opts) => {
    dnsCalls.push({ host, opts });
    if (host === 'registry.npmmirror.com') {
      return [{ address: '47.110.22.33', family: 4 }];
    }
    throw Object.assign(new Error(`ENOTFOUND ${host}`), { code: 'ENOTFOUND' });
  };
  const httpsRequestImpl = (opts) => {
    httpsCalls.push(opts);
    return createMockHttpsRequest({
      statusCode: 200,
      headers: { 'content-type': 'application/json; charset=utf-8' },
      chunks: [
        JSON.stringify({
          objects: [{ package: { name: '@deepseek-ai/dsh-pinned', version: '2.0.0', description: 'pinned ok' } }],
        }),
      ],
    });
  };

  const srv = await startSystemServer({ gateway, ctx, dnsLookupImpl, httpsRequestImpl });
  t.after(() => srv.close());

  const resp = await fetch(`${srv.baseUrl}/plugins/market/search`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ query: 'dsh-pinned', limit: 5 }),
  });
  assert.equal(resp.status, 200);
  const json = await resp.json();
  assert.equal(json.result.source, 'npm-registry');
  assert.equal(json.result.items.length, 1);
  assert.equal(json.result.items[0].name, '@deepseek-ai/dsh-pinned');

  // Verify DNS pre-resolution was invoked with { all: true, verbatim: true }
  assert.deepEqual(dnsCalls, [
    { host: 'registry.npmmirror.com', opts: { all: true, verbatim: true } },
  ]);

  // Verify transport-layer pinning: hostname=IP, servername=SNI, Host header, path
  assert.equal(httpsCalls.length, 1);
  const reqOpts = httpsCalls[0];
  assert.equal(reqOpts.protocol, 'https:');
  assert.equal(reqOpts.hostname, '47.110.22.33');
  assert.equal(reqOpts.family, 4);
  assert.equal(reqOpts.port, 443);
  assert.equal(reqOpts.servername, 'registry.npmmirror.com');
  assert.equal(reqOpts.headers.host, 'registry.npmmirror.com');
  assert.equal(reqOpts.headers.accept, 'application/json');
  assert.equal(reqOpts.path, '/-/v1/search?text=dsh-pinned&size=5');
  assert.equal(typeof reqOpts.lookup, 'function');

  // Verify custom lookup callback returns ONLY the pinned IP in both callback signatures
  await new Promise((resolve, reject) => {
    reqOpts.lookup('evil.rebind.test', (err, address, family) => {
      try {
        assert.equal(err, null);
        assert.equal(address, '47.110.22.33');
        assert.equal(family, 4);
        resolve();
      } catch (e) { reject(e); }
    });
  });
  await new Promise((resolve, reject) => {
    reqOpts.lookup('evil.rebind.test', { all: true }, (err, records) => {
      try {
        assert.equal(err, null);
        assert.deepEqual(records, [{ address: '47.110.22.33', family: 4 }]);
        resolve();
      } catch (e) { reject(e); }
    });
  });
});

// ---------------------------------------------------------------------------
// 3. Blocks DNS rebinding / reserved IP resolutions before httpsRequestImpl fires
// ---------------------------------------------------------------------------
test('POST /plugins/market/search npm fallback blocks private, metadata, and IANA reserved DNS records without connecting', async (t) => {
  const gateway = { has: () => false, async call() { throw new Error('unused'); } };
  const ctx = { get: () => null, logger: { warn: () => {}, debug: () => {} } };

  const blockedRecordSets = [
    [{ address: '127.0.0.1', family: 4 }],
    [{ address: '169.254.169.254', family: 4 }],
    [{ address: '100.100.100.200', family: 4 }],
    [{ address: '192.0.0.1', family: 4 }],
    [{ address: '192.0.2.10', family: 4 }],
    [{ address: '198.18.0.5', family: 4 }],
    [{ address: '198.51.100.9', family: 4 }],
    [{ address: '203.0.113.7', family: 4 }],
    [{ address: '::ffff:192.0.2.1', family: 6 }],
    [{ address: '64:ff9b::203.0.113.1', family: 6 }],
    // Mixed public + reserved IP in dual-stack response must fail closed
    [{ address: '104.16.25.34', family: 4 }, { address: '198.19.0.1', family: 4 }],
  ];

  let currentRecords = [];
  let httpsCallCount = 0;
  const srv = await startSystemServer({
    gateway,
    ctx,
    dnsLookupImpl: async () => currentRecords,
    httpsRequestImpl: () => {
      httpsCallCount += 1;
      throw new Error('httpsRequestImpl must not be called for blocked DNS records');
    },
  });
  t.after(() => srv.close());

  for (const records of blockedRecordSets) {
    currentRecords = records;
    const resp = await fetch(`${srv.baseUrl}/plugins/market/search`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ query: 'demo' }),
    });
    assert.equal(resp.status, 200);
    const json = await resp.json();
    assert.equal(json.result.source, 'npm-registry');
    assert.deepEqual(json.result.items, []);
    assert.match(json.result.error, /受限|安全策略/);
  }
  assert.equal(httpsCallCount, 0, 'no HTTPS connection may be attempted when DNS returns blocked IPs');
});

// ---------------------------------------------------------------------------
// 4. Rejects 3xx redirects, enforces strict JSON Content-Type, 1 MiB cap, and IP/registry failover
// ---------------------------------------------------------------------------
test('POST /plugins/market/search npm fallback rejects 3xx redirects, non-JSON/spoofed Content-Type, and >1 MiB bodies', async (t) => {
  const gateway = { has: () => false, async call() { throw new Error('unused'); } };
  const ctx = { get: () => null, logger: { warn: () => {}, debug: () => {} } };

  let mode = 'redirect';
  let destroyedCount = 0;
  const connectedHosts = [];

  const dnsLookupImpl = async (host) => {
    if (host === 'registry.npmmirror.com') {
      return [
        { address: '47.110.22.33', family: 4 },
        { address: '47.110.22.34', family: 4 },
      ];
    }
    if (host === 'registry.npmjs.org') {
      return [{ address: '104.16.25.34', family: 4 }];
    }
    throw new Error(`unexpected host ${host}`);
  };

  const httpsRequestImpl = (opts) => {
    connectedHosts.push({ host: opts.servername, ip: opts.hostname });
    if (mode === 'redirect') {
      return createMockHttpsRequest({
        statusCode: 302,
        headers: { location: 'http://169.254.169.254/latest/meta-data/' },
        keepOpen: true,
        onDestroy: () => { destroyedCount += 1; },
      });
    }
    if (mode === 'redirect-then-fallback-ok') {
      if (opts.servername === 'registry.npmmirror.com') {
        return createMockHttpsRequest({
          statusCode: 307,
          headers: { location: 'http://127.0.0.1:8080/evil' },
          onDestroy: () => { destroyedCount += 1; },
        });
      }
      return createMockHttpsRequest({
        statusCode: 200,
        headers: { 'content-type': 'application/vnd.npm.install-v1+json; charset=utf-8' },
        chunks: [JSON.stringify({ objects: [{ package: { name: 'fallback-ok', version: '1.0.0' } }] })],
      });
    }
    if (mode === 'spoofed-ct') {
      return createMockHttpsRequest({
        statusCode: 200,
        headers: { 'content-type': 'text/html; application/json' },
        chunks: ['<html>not json</html>'],
        onDestroy: () => { destroyedCount += 1; },
      });
    }
    if (mode === 'oversized-header') {
      return createMockHttpsRequest({
        statusCode: 200,
        headers: { 'content-type': 'application/json', 'content-length': String(1024 * 1024 + 1) },
        chunks: ['{}'],
        onDestroy: () => { destroyedCount += 1; },
      });
    }
    if (mode === 'oversized-stream') {
      const chunk = Buffer.alloc(300 * 1024, 0x20);
      return createMockHttpsRequest({
        statusCode: 200,
        headers: { 'content-type': 'application/json; charset=utf-8' },
        chunks: [chunk, chunk, chunk, chunk, chunk], // 1.5 MiB
        onDestroy: () => { destroyedCount += 1; },
      });
    }
    if (mode === 'multi-ip-failover') {
      if (opts.hostname === '47.110.22.33') {
        return createMockHttpsRequest({ error: Object.assign(new Error('ECONNREFUSED'), { code: 'ECONNREFUSED' }) });
      }
      return createMockHttpsRequest({
        statusCode: 200,
        headers: { 'content-type': 'application/json' },
        chunks: [JSON.stringify({ objects: [{ package: { name: 'second-ip-ok', version: '1.0.0' } }] })],
      });
    }
    throw new Error(`unknown mode ${mode}`);
  };

  const srv = await startSystemServer({ gateway, ctx, dnsLookupImpl, httpsRequestImpl });
  t.after(() => srv.close());

  const callSearch = async () => {
    const r = await fetch(`${srv.baseUrl}/plugins/market/search`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ query: 'demo' }),
    });
    assert.equal(r.status, 200);
    return r.json();
  };

  // 4a. 3xx redirect rejected on both registries
  mode = 'redirect';
  const rRedirect = await callSearch();
  assert.deepEqual(rRedirect.result.items, []);
  assert.match(rRedirect.result.error, /重定向|302/);
  assert.ok(destroyedCount >= 2);

  // 4b. 3xx on npmmirror falls back cleanly to npmjs (+json content type accepted)
  mode = 'redirect-then-fallback-ok';
  const rFallback = await callSearch();
  assert.equal(rFallback.result.items.length, 1);
  assert.equal(rFallback.result.items[0].name, 'fallback-ok');

  // 4c. Spoofed Content-Type rejected
  mode = 'spoofed-ct';
  const rSpoof = await callSearch();
  assert.deepEqual(rSpoof.result.items, []);
  assert.match(rSpoof.result.error, /非预期的响应类型/);

  // 4d. Oversized Content-Length rejected
  mode = 'oversized-header';
  const rOverHdr = await callSearch();
  assert.deepEqual(rOverHdr.result.items, []);
  assert.match(rOverHdr.result.error, /1048576/);

  // 4e. Oversized streaming body without Content-Length rejected
  mode = 'oversized-stream';
  const rOverStream = await callSearch();
  assert.deepEqual(rOverStream.result.items, []);
  assert.match(rOverStream.result.error, /1048576/);

  // 4f. Multi-IP failover on first pinned IP connect error
  mode = 'multi-ip-failover';
  connectedHosts.length = 0;
  const rMultiIp = await callSearch();
  assert.equal(rMultiIp.result.items.length, 1);
  assert.equal(rMultiIp.result.items[0].name, 'second-ip-ok');
  assert.deepEqual(connectedHosts, [
    { host: 'registry.npmmirror.com', ip: '47.110.22.33' },
    { host: 'registry.npmmirror.com', ip: '47.110.22.34' },
  ]);
});
