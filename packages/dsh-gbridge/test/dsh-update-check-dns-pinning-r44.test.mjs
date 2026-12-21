import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import test from 'node:test';
import {
  checkDshRegistryUpdate,
  DSH_DIST_TAG_SOURCES,
  isBlockedIpOrLocalHost,
} from '../lib/dsh-update-check.js';

function createMockHttpsRequest(handler) {
  const calls = [];
  const httpsRequestImpl = (options) => {
    const req = new EventEmitter();
    req.destroyed = false;
    req.destroy = (err) => {
      req.destroyed = true;
      if (err) {
        queueMicrotask(() => req.emit('error', err));
      }
    };
    req.end = () => {
      calls.push(options);
      queueMicrotask(() => {
        try {
          handler(options, req);
        } catch (err) {
          req.emit('error', err);
        }
      });
    };
    return req;
  };
  return { httpsRequestImpl, calls };
}

function emitMockResponse(req, { statusCode = 200, headers = {}, chunks = [], hangAfterHeaders = false }) {
  const res = new EventEmitter();
  res.statusCode = statusCode;
  res.headers = headers;
  res.complete = false;
  res.destroyed = false;
  res.pause = () => {};
  res.resume = () => {};
  res.destroy = () => {
    res.destroyed = true;
    queueMicrotask(() => res.emit('close'));
  };
  req.emit('response', res);
  if (!hangAfterHeaders) {
    queueMicrotask(() => {
      for (const chunk of chunks) {
        if (res.destroyed) return;
        res.emit('data', Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), 'utf8'));
      }
      if (!res.destroyed) {
        res.complete = true;
        res.emit('end');
        res.emit('close');
      }
    });
  }
  return res;
}

test('R44-A1: isBlockedIpOrLocalHost blocks all reserved/private/metadata/transition IPv4 & IPv6 ranges and allows public IPs', () => {
  const blocked = [
    // Localhost & empty
    '',
    'localhost',
    'registry.localhost',
    // Unspecified & loopback
    '0.0.0.0',
    '0.1.2.3',
    '127.0.0.1',
    '127.255.255.254',
    '::',
    '::1',
    '[::1]',
    // RFC1918
    '10.0.0.1',
    '172.16.0.1',
    '172.31.255.254',
    '192.168.1.1',
    // CGNAT & Alibaba Cloud metadata
    '100.64.0.1',
    '100.100.100.200',
    '100.127.255.254',
    // Link-local & AWS/GCP/Azure metadata
    '169.254.0.1',
    '169.254.169.254',
    'fe80::1',
    '[fe80::1%eth0]',
    // ULA & AWS IPv6 metadata
    'fc00::1',
    'fd00:ec2::254',
    '[fd00:ec2::254]',
    // Deprecated site-local fec0::/10
    'fec0::1',
    'feff:ffff::1',
    // IPv4-mapped / IPv4-translated / IPv4-compatible
    '::ffff:127.0.0.1',
    '::ffff:169.254.169.254',
    '::ffff:100.100.100.200',
    '::ffff:10.0.0.1',
    '0:0:0:0:0:ffff:7f00:1',
    '::ffff:0:192.168.1.1',
    '::127.0.0.1',
    '::10.0.0.1',
    // NAT64 64:ff9b::/96 and 64:ff9b:1::/48
    '64:ff9b::104.16.25.34',
    '64:ff9b::127.0.0.1',
    '64:ff9b:1::1',
    '64:ff9b:1:abcd::1',
    // 6to4 & Teredo
    '2002:c000:0204::1',
    '192.88.99.1',
    '2001:0000:4136:e378:8000:63bf:3fff:fdd2',
    // Multicast, reserved, documentation, benchmarking, ORCHID, discard
    '224.0.0.1',
    '240.0.0.1',
    '255.255.255.255',
    'ff02::1',
    '192.0.0.1',
    '192.0.2.1',
    '198.18.0.1',
    '198.51.100.1',
    '203.0.113.1',
    '100::1',
    '2001:db8::1',
    '2001:2::1',
    '2001:10::1',
    '2001:20::1',
    // Malformed literals fail closed
    '256.0.0.1',
    '1::2::3',
    '::gggg',
  ];

  for (const ip of blocked) {
    assert.equal(isBlockedIpOrLocalHost(ip), true, `expected ${ip || '(empty)'} to be blocked`);
  }

  const allowed = [
    '104.16.25.34',
    '100.63.255.255',
    '100.128.0.1',
    '172.15.255.255',
    '172.32.0.1',
    '192.0.1.1',
    '192.88.98.255',
    '198.51.101.1',
    '203.0.114.1',
    '2606:4700::6810:1922',
    '64:ff9b:2::1',
    '2001:db9::1',
    '2001:30::1',
  ];

  for (const ip of allowed) {
    assert.equal(isBlockedIpOrLocalHost(ip), false, `expected public IP ${ip} to be allowed`);
  }
});

test('R44-A1: default transport pins validated DNS IP via https.request with SNI, Host header, and pinned lookup', async () => {
  let dnsCalls = 0;
  const dnsOptionsSeen = [];
  const dnsLookupImpl = async (hostname, opts) => {
    dnsCalls += 1;
    dnsOptionsSeen.push({ hostname, opts });
    // Simulate DNS rebinding: any second lookup would return 127.0.0.1
    if (dnsCalls === 1 && hostname === 'registry.npmjs.org') {
      return [{ address: '104.16.25.34', family: 4 }];
    }
    return [{ address: '127.0.0.1', family: 4 }];
  };

  const lookupSnapshots = [];
  const { httpsRequestImpl, calls } = createMockHttpsRequest((options, req) => {
    options.lookup('registry.npmjs.org', {}, (err, addr, family) => {
      lookupSnapshots.push({ mode: 'single', err, addr, family });
    });
    options.lookup('registry.npmjs.org', { all: true }, (err, list) => {
      lookupSnapshots.push({ mode: 'all', err, list });
    });
    options.lookup('registry.npmjs.org', (err, addr, family) => {
      lookupSnapshots.push({ mode: 'fn', err, addr, family });
    });
    emitMockResponse(req, {
      statusCode: 200,
      headers: { 'content-type': 'application/json; charset=utf-8' },
      chunks: [JSON.stringify({ latest: '0.4.0', next: '0.5.0-rc.1' })],
    });
  });

  const result = await checkDshRegistryUpdate('0.3.0', { dnsLookupImpl, httpsRequestImpl });
  assert.equal(result.hasUpdate, true);
  assert.equal(result.source, 'npmjs');
  assert.equal(result.recommendedVersion, '0.4.0');
  assert.equal(dnsCalls, 1);
  assert.deepEqual(dnsOptionsSeen[0], {
    hostname: 'registry.npmjs.org',
    opts: { all: true, verbatim: true },
  });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].protocol, 'https:');
  assert.equal(calls[0].hostname, '104.16.25.34');
  assert.equal(calls[0].family, 4);
  assert.equal(calls[0].port, 443);
  assert.equal(calls[0].servername, 'registry.npmjs.org');
  assert.equal(calls[0].headers.host, 'registry.npmjs.org');
  assert.equal(calls[0].headers.accept, 'application/json');
  assert.equal(calls[0].path, '/-/package/%40deepseek-ai%2Fdsh/dist-tags');
  assert.deepEqual(lookupSnapshots, [
    { mode: 'single', err: null, addr: '104.16.25.34', family: 4 },
    { mode: 'all', err: null, list: [{ address: '104.16.25.34', family: 4 }] },
    { mode: 'fn', err: null, addr: '104.16.25.34', family: 4 },
  ]);
});

test('R44-A1: mixed public + reserved/metadata/transition IPs fail closed before httpsRequestImpl and fall back to safe mirror', async () => {
  const poisonedRecords = [
    { address: '127.0.0.1', family: 4 },
    { address: '169.254.169.254', family: 4 },
    { address: '100.100.100.200', family: 4 },
    { address: 'fd00:ec2::254', family: 6 },
    { address: 'fec0::1', family: 6 },
    { address: '::ffff:127.0.0.1', family: 6 },
    { address: '64:ff9b::104.16.25.34', family: 6 },
    { address: '64:ff9b:1::1', family: 6 },
    { address: '2002:c000:0204::1', family: 6 },
    { address: '2001::1', family: 6 },
  ];

  // 1. Both sources poisoned -> never calls httpsRequestImpl, reports sanitized policy error
  for (const bad of poisonedRecords) {
    const { httpsRequestImpl, calls } = createMockHttpsRequest((_opts, req) => {
      emitMockResponse(req, {
        statusCode: 200,
        headers: { 'content-type': 'application/json' },
        chunks: [JSON.stringify({ latest: '0.9.9' })],
      });
    });
    const res = await checkDshRegistryUpdate('0.3.0', {
      dnsLookupImpl: async () => [{ address: '104.16.25.34', family: 4 }, bad],
      httpsRequestImpl,
    });
    assert.equal(res.hasUpdate, false);
    assert.equal(calls.length, 0, `${bad.address}: must never invoke httpsRequestImpl`);
    assert.match(res.error, /目标地址被安全策略拦截/);
    assert.doesNotMatch(res.error, new RegExp(bad.address.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')));
  }

  // 2. Primary hijacked to cloud metadata -> blocked before connect, falls back to clean mirror
  {
    const { httpsRequestImpl, calls } = createMockHttpsRequest((_opts, req) => {
      emitMockResponse(req, {
        statusCode: 200,
        headers: { 'content-type': 'application/json' },
        chunks: [JSON.stringify({ latest: '0.4.2' })],
      });
    });
    const res = await checkDshRegistryUpdate('0.3.0', {
      dnsLookupImpl: async (hostname) => (
        hostname === 'registry.npmjs.org'
          ? [{ address: '169.254.169.254', family: 4 }]
          : [{ address: '47.246.48.234', family: 4 }]
      ),
      httpsRequestImpl,
    });
    assert.equal(res.hasUpdate, true);
    assert.equal(res.source, 'mirror');
    assert.equal(res.recommendedVersion, '0.4.2');
    assert.equal(calls.length, 1);
    assert.equal(calls[0].hostname, '47.246.48.234');
    assert.equal(calls[0].servername, 'registry.npmmirror.com');
  }

  // 3. Empty DNS answer & DNS error fail closed
  for (const dnsLookupImpl of [async () => [], async () => { throw new Error('ENOTFOUND'); }]) {
    const { httpsRequestImpl, calls } = createMockHttpsRequest(() => {
      throw new Error('must not be called');
    });
    const res = await checkDshRegistryUpdate('0.3.0', { dnsLookupImpl, httpsRequestImpl });
    assert.equal(res.hasUpdate, false);
    assert.equal(calls.length, 0);
    assert.match(res.error, /连接失败/);
  }
});

test('R44-A1: pinned transport supports multi-IP fallback and rejects 3xx redirects without following Location', async () => {
  // 1. Multi-IP fallback: IPv6 fails -> falls back to IPv4 with same SNI & Host
  {
    const attempted = [];
    const { httpsRequestImpl } = createMockHttpsRequest((options, req) => {
      attempted.push({
        hostname: options.hostname,
        family: options.family,
        servername: options.servername,
        hostHeader: options.headers.host,
      });
      if (options.family === 6) {
        req.emit('error', Object.assign(new Error('EHOSTUNREACH'), { code: 'EHOSTUNREACH' }));
        return;
      }
      emitMockResponse(req, {
        statusCode: 200,
        headers: { 'content-type': 'application/json' },
        chunks: [JSON.stringify({ latest: '0.4.1' })],
      });
    });

    const res = await checkDshRegistryUpdate('0.3.0', {
      dnsLookupImpl: async () => [
        { address: '2606:4700::6810:1922', family: 6 },
        { address: '104.16.25.34', family: 4 },
      ],
      httpsRequestImpl,
    });
    assert.equal(res.hasUpdate, true);
    assert.equal(res.recommendedVersion, '0.4.1');
    assert.deepEqual(attempted, [
      { hostname: '2606:4700::6810:1922', family: 6, servername: 'registry.npmjs.org', hostHeader: 'registry.npmjs.org' },
      { hostname: '104.16.25.34', family: 4, servername: 'registry.npmjs.org', hostHeader: 'registry.npmjs.org' },
    ]);
  }

  // 2. 3xx redirect is rejected and never followed; req/res are destroyed
  {
    const destroyed = [];
    const { httpsRequestImpl, calls } = createMockHttpsRequest((_options, req) => {
      const res = emitMockResponse(req, {
        statusCode: 302,
        headers: { location: 'http://169.254.169.254/latest/meta-data/' },
        chunks: ['redirect'],
      });
      destroyed.push({ req, res });
    });

    const res = await checkDshRegistryUpdate('0.3.0', {
      dnsLookupImpl: async () => [{ address: '104.16.25.34', family: 4 }],
      httpsRequestImpl,
    });
    assert.equal(res.hasUpdate, false);
    assert.equal(calls.length, DSH_DIST_TAG_SOURCES.length);
    assert.match(res.error, /HTTP 302/);
    for (const pair of destroyed) {
      assert.equal(pair.req.destroyed, true);
      assert.equal(pair.res.destroyed, true);
    }
  }
});

test('R44-A1: pinned transport enforces AbortSignal timeout and 64 KiB response size limit', async () => {
  // 1. Timeout while response body hangs after headers
  {
    let capturedReq = null;
    let capturedRes = null;
    const { httpsRequestImpl } = createMockHttpsRequest((_options, req) => {
      capturedReq = req;
      capturedRes = emitMockResponse(req, {
        statusCode: 200,
        headers: { 'content-type': 'application/json' },
        hangAfterHeaders: true,
      });
    });

    const res = await checkDshRegistryUpdate('0.3.0', {
      dnsLookupImpl: async () => [{ address: '104.16.25.34', family: 4 }],
      httpsRequestImpl,
      timeoutMs: 40,
    });
    assert.equal(res.hasUpdate, false);
    assert.match(res.error, /超时/);
    assert.equal(capturedReq?.destroyed, true);
    assert.equal(capturedRes?.destroyed, true);
  }

  // 2. Timeout while DNS lookup hangs
  {
    const { httpsRequestImpl, calls } = createMockHttpsRequest(() => {
      throw new Error('must not be called');
    });
    const res = await checkDshRegistryUpdate('0.3.0', {
      dnsLookupImpl: () => new Promise(() => {}),
      httpsRequestImpl,
      timeoutMs: 30,
    });
    assert.equal(res.hasUpdate, false);
    assert.match(res.error, /超时/);
    assert.equal(calls.length, 0);
  }

  // 3. Content-Length > 64 KiB rejected early and destroys req/res
  {
    let capturedReq = null;
    let capturedRes = null;
    const { httpsRequestImpl } = createMockHttpsRequest((_options, req) => {
      capturedReq = req;
      capturedRes = emitMockResponse(req, {
        statusCode: 200,
        headers: { 'content-type': 'application/json', 'content-length': String(65537) },
        chunks: [JSON.stringify({ latest: '0.4.0' })],
      });
    });
    const res = await checkDshRegistryUpdate('0.3.0', {
      dnsLookupImpl: async () => [{ address: '104.16.25.34', family: 4 }],
      httpsRequestImpl,
    });
    assert.equal(res.hasUpdate, false);
    assert.match(res.error, /响应超过 64 KB/);
    assert.equal(capturedReq?.destroyed, true);
    assert.equal(capturedRes?.destroyed, true);
  }

  // 4. Streaming body > 64 KiB rejected and destroys req/res
  {
    let capturedReq = null;
    let capturedRes = null;
    const { httpsRequestImpl } = createMockHttpsRequest((_options, req) => {
      capturedReq = req;
      capturedRes = emitMockResponse(req, {
        statusCode: 200,
        headers: { 'content-type': 'application/json' },
        chunks: ['{"latest":"0.4.0","pad":"', 'a'.repeat(40000), 'b'.repeat(40000), '"}'],
      });
    });
    const res = await checkDshRegistryUpdate('0.3.0', {
      dnsLookupImpl: async () => [{ address: '104.16.25.34', family: 4 }],
      httpsRequestImpl,
    });
    assert.equal(res.hasUpdate, false);
    assert.match(res.error, /响应超过 64 KB/);
    assert.equal(capturedReq?.destroyed, true);
    assert.equal(capturedRes?.destroyed, true);
  }
});

test('R44-A1: explicit fetchImpl remains backwards-compatible without invoking httpsRequestImpl', async () => {
  let fetchCalls = 0;
  const { httpsRequestImpl, calls } = createMockHttpsRequest(() => {
    throw new Error('httpsRequestImpl must not be called when custom fetchImpl is provided');
  });

  const res = await checkDshRegistryUpdate('0.3.0', {
    fetchImpl: async () => {
      fetchCalls += 1;
      return new Response(JSON.stringify({ latest: '0.4.5' }), {
        headers: { 'content-type': 'application/json' },
      });
    },
    httpsRequestImpl,
  });

  assert.equal(res.hasUpdate, true);
  assert.equal(res.recommendedVersion, '0.4.5');
  assert.equal(fetchCalls, 1);
  assert.equal(calls.length, 0);
});
