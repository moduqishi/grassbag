import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { EventEmitter } from 'node:events';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { gzipSync } from 'node:zlib';
import {
  createPluginAutoUpdater,
  isBlockedIpOrLocalHost,
} from '../lib/plugin-auto-update.js';

function createDesktopFixtures() {
  const pluginManager = {
    listBundles: async () => [
      {
        name: 'dsh-gbridge',
        version: '0.2.11',
        installed: true,
        enabled: true,
        availability: 'profile',
        removable: true,
        update: 'tarball',
      },
    ],
    removeBundle: async () => ({ application: 'applied' }),
    installBundle: async () => ({ application: 'applied' }),
  };
  const hub = {
    activeTurns: new Map(),
    pendingTurnEndTimers: new Map(),
    pendingInteractions: new Map(),
    publish() {},
  };
  const ctx = {
    get(key) {
      if (key === 'profileContext') return { name: 'desktop' };
      if (key === 'pluginManager') return pluginManager;
      if (key === 'hmr') return { active: true };
      return undefined;
    },
  };
  return { ctx, hub };
}

function makeReleasePayload({ version = '0.2.12', sha256, tag = 'v1.9.9', repo = 'moduqishi/grassbag', includeAssets = false } = {}) {
  return {
    tag_name: tag,
    body: sha256
      ? `Release notes\n<!-- grassbag-pc-gbridge-v1 version=${version} sha256=${sha256} -->`
      : 'Release notes',
    assets: includeAssets
      ? [
        {
          name: 'dsh-gbridge.tgz',
          browser_download_url: `https://github.com/${repo}/releases/download/${tag}/dsh-gbridge.tgz`,
        },
        {
          name: 'SHA256SUMS.txt',
          browser_download_url: `https://github.com/${repo}/releases/download/${tag}/SHA256SUMS.txt`,
        },
      ]
      : [],
  };
}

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

test('R43-A1: isBlockedIpOrLocalHost blocks all newly added reserved IPv4 and IPv6 ranges with exact boundaries', () => {
  const blockedIpv4 = [
    // 192.0.0.0/24 (IETF Protocol Assignments)
    '192.0.0.0',
    '192.0.0.1',
    '192.0.0.255',
    '::ffff:192.0.0.1',
    '::ffff:0:192.0.0.1',
    '::192.0.0.1',
    // 192.0.2.0/24 (TEST-NET-1)
    '192.0.2.0',
    '192.0.2.42',
    '192.0.2.255',
    '::ffff:192.0.2.1',
    // 192.88.99.0/24 (6to4 Relay Anycast)
    '192.88.99.0',
    '192.88.99.1',
    '192.88.99.255',
    '::ffff:192.88.99.1',
    // 198.51.100.0/24 (TEST-NET-2)
    '198.51.100.0',
    '198.51.100.10',
    '198.51.100.255',
    '::ffff:198.51.100.1',
    // 203.0.113.0/24 (TEST-NET-3)
    '203.0.113.0',
    '203.0.113.100',
    '203.0.113.255',
    '::ffff:203.0.113.1',
    // Malformed IPv4 literal fails closed
    '256.0.0.1',
    '999.1.2.3',
  ];

  for (const ip of blockedIpv4) {
    assert.equal(isBlockedIpOrLocalHost(ip), true, `expected IPv4/embedded ${ip} to be blocked`);
  }

  const blockedIpv6 = [
    // fec0::/10 (deprecated site-local)
    'fec0::',
    'fec0::1',
    'feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff',
    '[fec0::1%eth0]',
    // 100::/64 (discard-only)
    '100::',
    '100::1',
    '0100:0000:0000:0000:ffff:ffff:ffff:ffff',
    '[100::abcd]',
    // 2001:db8::/32 (documentation)
    '2001:db8::',
    '2001:db8::1',
    '2001:0db8:ffff:ffff:ffff:ffff:ffff:ffff',
    '[2001:db8:85a3::8a2e:370:7334]',
    // 2001:10::/28 (ORCHID)
    '2001:10::',
    '2001:10::1',
    '2001:1f:ffff:ffff::1',
    '[2001:1a::1]',
    // 2001:20::/28 (ORCHIDv2)
    '2001:20::',
    '2001:20::1',
    '2001:2f:ffff:ffff::1',
    '[2001:28::1]',
    // 2001:2::/48 (benchmarking)
    '2001:2::',
    '2001:2:0::1',
    '2001:0002:0000:ffff:ffff:ffff:ffff:ffff',
    '[2001:2::dead:beef]',
  ];

  for (const ip of blockedIpv6) {
    assert.equal(isBlockedIpOrLocalHost(ip), true, `expected IPv6 ${ip} to be blocked`);
  }

  const allowedPublic = [
    // Adjacent IPv4 boundaries
    '192.0.1.1',
    '192.0.3.1',
    '192.88.98.255',
    '192.88.100.1',
    '198.51.99.255',
    '198.51.101.1',
    '203.0.112.255',
    '203.0.114.1',
    '140.82.121.6',
    // Adjacent IPv6 boundaries
    '100:0:0:1::1',
    '101::1',
    '2001:db7::1',
    '2001:db9::1',
    '2001:f::1',
    '2001:30::1',
    '2001:2:1::1',
    '2001:3::1',
    '2606:50c0:8000::153',
  ];

  for (const ip of allowedPublic) {
    assert.equal(isBlockedIpOrLocalHost(ip), false, `expected public IP ${ip} to be allowed`);
  }
});

test('R43-A1: default fetch path pins validated DNS IP to node:https with Host, SNI servername, and pinned lookup (prevents TOCTOU rebinding)', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-r43-pin-'));
  try {
    const validTgz = gzipSync(Buffer.from('gbridge-0.2.12-pinned', 'utf8'));
    const validSha = createHash('sha256').update(validTgz).digest('hex');
    const releasePayload = makeReleasePayload({ version: '0.2.12', sha256: validSha });

    let dnsCalls = 0;
    const dnsLookupImpl = async (hostname) => {
      dnsCalls += 1;
      // Simulate DNS rebinding: first call returns public IP, any second call would return 127.0.0.1
      if (dnsCalls === 1 && hostname === 'api.github.com') {
        return [{ address: '140.82.121.6', family: 4 }];
      }
      return [{ address: '127.0.0.1', family: 4 }];
    };

    const lookupSnapshots = [];
    const { httpsRequestImpl, calls } = createMockHttpsRequest((options, req) => {
      // Exercise both lookup callback signatures (single and { all: true })
      options.lookup('api.github.com', {}, (err, addr, family) => {
        lookupSnapshots.push({ mode: 'single', err, addr, family });
      });
      options.lookup('api.github.com', { all: true }, (err, list) => {
        lookupSnapshots.push({ mode: 'all', err, list });
      });
      options.lookup('api.github.com', (err, addr, family) => {
        lookupSnapshots.push({ mode: 'fn', err, addr, family });
      });

      emitMockResponse(req, {
        statusCode: 200,
        headers: { 'content-type': 'application/json' },
        chunks: [JSON.stringify(releasePayload)],
      });
    });

    const { ctx, hub } = createDesktopFixtures();
    const updater = createPluginAutoUpdater({
      ctx,
      hub,
      bridgeVersion: '0.2.11',
      dshHome,
      releaseApiUrls: ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
      // Leave fetchImpl unset so default fetchImpl === globalThis.fetch path is exercised
      dnsLookupImpl,
      httpsRequestImpl,
      enableTimers: false,
    });

    try {
      const st = await updater.checkForUpdates();
      assert.equal(st.phase, 'idle', `unexpected error: ${st.lastError}`);
      assert.equal(st.bridgeUpdate.releaseTag, 'v1.9.9');
      assert.equal(dnsCalls, 1, 'DNS lookup must be performed exactly once per hop');
      assert.equal(calls.length, 1);

      const reqOpts = calls[0];
      assert.equal(reqOpts.protocol, 'https:');
      assert.equal(reqOpts.hostname, '140.82.121.6');
      assert.equal(reqOpts.family, 4);
      assert.equal(reqOpts.port, 443);
      assert.equal(reqOpts.servername, 'api.github.com');
      assert.equal(reqOpts.headers.host, 'api.github.com');
      assert.equal(reqOpts.path, '/repos/moduqishi/grassbag/releases/latest');

      assert.deepEqual(lookupSnapshots, [
        { mode: 'single', err: null, addr: '140.82.121.6', family: 4 },
        { mode: 'all', err: null, list: [{ address: '140.82.121.6', family: 4 }] },
        { mode: 'fn', err: null, addr: '140.82.121.6', family: 4 },
      ]);
    } finally {
      updater.dispose();
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('R43-A1: pinned node:https path supports multi-IP fallback and rejects DNS responses containing reserved IPs', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-r43-multi-'));
  try {
    const validTgz = gzipSync(Buffer.from('gbridge-0.2.12-fallback', 'utf8'));
    const validSha = createHash('sha256').update(validTgz).digest('hex');
    const releasePayload = makeReleasePayload({ version: '0.2.12', sha256: validSha });

    // 1. Multi-IP fallback: first IP (IPv6) fails to connect -> falls back to second pinned IP (IPv4)
    {
      const attempted = [];
      const { httpsRequestImpl } = createMockHttpsRequest((options, req) => {
        attempted.push({
          hostname: options.hostname,
          family: options.family,
          servername: options.servername,
          hostHeader: options.headers.host,
        });
        if (options.hostname === '2606:50c0:8000::153') {
          req.emit('error', Object.assign(new Error('connect EHOSTUNREACH 2606:50c0:8000::153'), { code: 'EHOSTUNREACH' }));
          return;
        }
        emitMockResponse(req, {
          statusCode: 200,
          headers: { 'content-type': 'application/json' },
          chunks: [JSON.stringify(releasePayload)],
        });
      });

      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        releaseApiUrls: ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
        dnsLookupImpl: async () => [
          { address: '2606:50c0:8000::153', family: 6 },
          { address: '140.82.121.6', family: 4 },
        ],
        httpsRequestImpl,
        enableTimers: false,
      });

      try {
        const st = await updater.checkForUpdates();
        assert.equal(st.phase, 'idle', `unexpected error: ${st.lastError}`);
        assert.equal(st.bridgeUpdate.releaseTag, 'v1.9.9');
        assert.deepEqual(attempted, [
          { hostname: '2606:50c0:8000::153', family: 6, servername: 'api.github.com', hostHeader: 'api.github.com' },
          { hostname: '140.82.121.6', family: 4, servername: 'api.github.com', hostHeader: 'api.github.com' },
        ]);
      } finally {
        updater.dispose();
      }
    }

    // 2. Mixed public + reserved IP (any new IPv4/IPv6 reserved range) fails closed before any https request
    const reservedRecords = [
      { label: '192.0.0.1', rec: { address: '192.0.0.1', family: 4 } },
      { label: '192.0.2.1', rec: { address: '192.0.2.1', family: 4 } },
      { label: '192.88.99.1', rec: { address: '192.88.99.1', family: 4 } },
      { label: '198.51.100.1', rec: { address: '198.51.100.1', family: 4 } },
      { label: '203.0.113.1', rec: { address: '203.0.113.1', family: 4 } },
      { label: 'fec0::1', rec: { address: 'fec0::1', family: 6 } },
      { label: '100::1', rec: { address: '100::1', family: 6 } },
      { label: '2001:db8::1', rec: { address: '2001:db8::1', family: 6 } },
      { label: '2001:10::1', rec: { address: '2001:10::1', family: 6 } },
      { label: '2001:20::1', rec: { address: '2001:20::1', family: 6 } },
      { label: '2001:2::1', rec: { address: '2001:2::1', family: 6 } },
    ];
    for (const tc of reservedRecords) {
      const { httpsRequestImpl, calls } = createMockHttpsRequest((_options, req) => {
        emitMockResponse(req, { statusCode: 200, chunks: [JSON.stringify(releasePayload)] });
      });
      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        releaseApiUrls: ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
        dnsLookupImpl: async () => [
          { address: '140.82.121.6', family: 4 },
          tc.rec,
        ],
        httpsRequestImpl,
        enableTimers: false,
      });
      try {
        const st = await updater.checkForUpdates();
        assert.equal(st.phase, 'error', `${tc.label}: must fail closed`);
        assert.match(String(st.lastError || ''), /blocked IP/i, `${tc.label}: unexpected error ${st.lastError}`);
        assert.equal(calls.length, 0, `${tc.label}: must never invoke httpsRequestImpl`);
      } finally {
        updater.dispose();
      }
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('R43-A1: pinned node:https path validates and pins each redirect hop, and enforces timeout & maxBytes', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-r43-hop-'));
  try {
    const validTgz = gzipSync(Buffer.from('gbridge-0.2.12-redirect', 'utf8'));
    const validSha = createHash('sha256').update(validTgz).digest('hex');
    const releasePayload = makeReleasePayload({ version: '0.2.12', sha256: validSha });

    // 1. Valid redirect hop: each hop is resolved & pinned independently with its own Host + SNI
    {
      const { httpsRequestImpl, calls } = createMockHttpsRequest((options, req) => {
        if (options.servername === 'api.github.com') {
          emitMockResponse(req, {
            statusCode: 302,
            headers: { location: 'https://objects.githubusercontent.com/github-production-release-asset/1/latest.json' },
            chunks: ['redirecting'],
          });
          return;
        }
        emitMockResponse(req, {
          statusCode: 200,
          headers: { 'content-type': 'application/json' },
          chunks: [JSON.stringify(releasePayload)],
        });
      });

      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        releaseApiUrls: ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
        dnsLookupImpl: async (hostname) => {
          if (hostname === 'api.github.com') return [{ address: '140.82.121.6', family: 4 }];
          if (hostname === 'objects.githubusercontent.com') return [{ address: '185.199.108.133', family: 4 }];
          throw new Error(`unexpected host ${hostname}`);
        },
        httpsRequestImpl,
        enableTimers: false,
      });

      try {
        const st = await updater.checkForUpdates();
        assert.equal(st.phase, 'idle', `unexpected error: ${st.lastError}`);
        assert.equal(calls.length, 2);
        assert.equal(calls[0].hostname, '140.82.121.6');
        assert.equal(calls[0].servername, 'api.github.com');
        assert.equal(calls[0].headers.host, 'api.github.com');
        assert.equal(calls[1].hostname, '185.199.108.133');
        assert.equal(calls[1].servername, 'objects.githubusercontent.com');
        assert.equal(calls[1].headers.host, 'objects.githubusercontent.com');
      } finally {
        updater.dispose();
      }
    }

    // 2. Redirect hop resolving to a newly added reserved IP (203.0.113.10 / 2001:10::1) fails closed before second request
    for (const reboundRec of [
      { address: '203.0.113.10', family: 4 },
      { address: '2001:10::1', family: 6 },
    ]) {
      const { httpsRequestImpl, calls } = createMockHttpsRequest((_options, req) => {
        emitMockResponse(req, {
          statusCode: 302,
          headers: { location: 'https://objects.githubusercontent.com/github-production-release-asset/1/latest.json' },
          chunks: ['redirecting'],
        });
      });
      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        releaseApiUrls: ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
        dnsLookupImpl: async (hostname) => {
          if (hostname === 'api.github.com') return [{ address: '140.82.121.6', family: 4 }];
          return [reboundRec];
        },
        httpsRequestImpl,
        enableTimers: false,
      });
      try {
        const st = await updater.checkForUpdates();
        assert.equal(st.phase, 'error');
        assert.match(String(st.lastError || ''), /blocked IP/i);
        assert.equal(calls.length, 1, `must never send hop 1 request to ${reboundRec.address}`);
      } finally {
        updater.dispose();
      }
    }

    // 3. Timeout aborts hanging body after headers and destroys req/res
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

      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        releaseApiUrls: ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
        dnsLookupImpl: async () => [{ address: '140.82.121.6', family: 4 }],
        httpsRequestImpl,
        fetchTimeoutMs: 60,
        enableTimers: false,
      });

      try {
        const st = await updater.checkForUpdates();
        assert.equal(st.phase, 'error');
        assert.match(String(st.lastError || ''), /timed out/i);
        assert.equal(capturedReq?.destroyed, true, 'req must be destroyed on timeout');
        assert.equal(capturedRes?.destroyed, true, 'res must be destroyed on timeout');
      } finally {
        updater.dispose();
      }
    }

    // 3. Streaming response exceeding maxTextBytes is rejected early and destroys req/res
    {
      let capturedReq = null;
      let capturedRes = null;
      const { httpsRequestImpl } = createMockHttpsRequest((_options, req) => {
        capturedReq = req;
        capturedRes = emitMockResponse(req, {
          statusCode: 200,
          headers: { 'content-type': 'application/json' },
          chunks: ['x'.repeat(128), 'y'.repeat(128)],
        });
      });

      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        releaseApiUrls: ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
        dnsLookupImpl: async () => [{ address: '140.82.121.6', family: 4 }],
        httpsRequestImpl,
        maxTextBytes: 100,
        enableTimers: false,
      });

      try {
        const st = await updater.checkForUpdates();
        assert.equal(st.phase, 'error');
        assert.match(String(st.lastError || ''), /exceeded limit/i);
        assert.equal(capturedReq?.destroyed, true, 'req must be destroyed on byte limit exceeded');
        assert.equal(capturedRes?.destroyed, true, 'res must be destroyed on byte limit exceeded');
      } finally {
        updater.dispose();
      }
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('R43-A1: custom injected fetchImpl remains supported without invoking node:https', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-r43-compat-'));
  try {
    const validTgz = gzipSync(Buffer.from('gbridge-0.2.12-custom-fetch', 'utf8'));
    const validSha = createHash('sha256').update(validTgz).digest('hex');
    const releasePayload = makeReleasePayload({ version: '0.2.12', sha256: validSha });

    let customFetchCalled = 0;
    const { httpsRequestImpl, calls } = createMockHttpsRequest(() => {
      throw new Error('httpsRequestImpl must not be called when custom fetchImpl is provided');
    });

    const { ctx, hub } = createDesktopFixtures();
    const updater = createPluginAutoUpdater({
      ctx,
      hub,
      bridgeVersion: '0.2.11',
      dshHome,
      releaseApiUrls: ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
      fetchImpl: async () => {
        customFetchCalled += 1;
        return new Response(JSON.stringify(releasePayload), { status: 200 });
      },
      httpsRequestImpl,
      enableTimers: false,
    });

    try {
      const st = await updater.checkForUpdates();
      assert.equal(st.phase, 'idle', `unexpected error: ${st.lastError}`);
      assert.equal(st.bridgeUpdate.releaseTag, 'v1.9.9');
      assert.equal(customFetchCalled, 1);
      assert.equal(calls.length, 0);
    } finally {
      updater.dispose();
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});
