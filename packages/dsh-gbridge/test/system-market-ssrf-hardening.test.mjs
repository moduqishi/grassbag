import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';

import { Router, sendError, sendJson } from '../lib/http-util.js';
import {
  isBlockedMarketOrRegistryHost,
  normalizeDiscoverUrl,
  registerSystemDomain,
  validateHttpMarketUrl,
  validateHttpMarketUrlWithDns,
} from '../lib/domains/system.js';

async function startSystemServer({ gateway, ctx, dnsLookup }) {
  const router = new Router();
  registerSystemDomain(router, { ctx, gateway, dnsLookup });
  const peer = { id: 'p-r42-a3-ssrf', signal: new AbortController().signal };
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

// ---------------------------------------------------------------------------
// 1. Expanded IPv4/IPv6 private, CGNAT, ULA, NAT64, 6to4, Teredo, Site-Local,
//    Multicast, and Reserved range blocking in isBlockedMarketOrRegistryHost
// ---------------------------------------------------------------------------
test('isBlockedMarketOrRegistryHost and validateHttpMarketUrl block RFC 1918, CGNAT, ULA, NAT64, 6to4, Teredo, Site-Local, Multicast, and Reserved ranges', () => {
  const blockedHosts = [
    // RFC 1918 private IPv4
    '10.0.0.1',
    '10.255.255.254',
    '172.16.0.1',
    '172.20.10.5',
    '172.31.255.254',
    '192.168.0.1',
    '192.168.255.254',
    // CGNAT 100.64.0.0/10 (including Alibaba Cloud IMDS 100.100.100.200)
    '100.64.0.1',
    '100.100.100.200',
    '100.127.255.254',
    // Multicast 224.0.0.0/4 & Reserved 240.0.0.0/4
    '224.0.0.1',
    '239.255.255.255',
    '240.0.0.1',
    '255.255.255.255',
    // Malformed IPv4 literals (fail closed)
    '256.0.0.1',
    '999.1.1.1',
    '1.2.3.9999',
    // IPv6 ULA fc00::/7 (including AWS IPv6 IMDS fd00:ec2::254)
    'fc00::1',
    '[fc00::1]',
    'fd00::1',
    '[fd00:ec2::254]',
    'fdff:ffff::1',
    // IPv6 NAT64 (64:ff9b::/96 and 64:ff9b:1::/96)
    '[64:ff9b::1]',
    '[64:ff9b::169.254.169.254]',
    '[64:ff9b::10.0.0.1]',
    '[64:ff9b:1::1]',
    '[64:ff9b:1::100.100.100.200]',
    // IPv6 6to4 (2002::/16)
    '[2002::1]',
    '[2002:a9fe:a9fe::1]',
    '[2002:0a00:0001::1]',
    // IPv6 Teredo (2001:0000::/32)
    '[2001:0000::1]',
    '[2001:0:4136:e378:8000:63bf:5601:5601]',
    // IPv6 deprecated Site-Local (fec0::/10)
    '[fec0::1]',
    '[feff:ffff::1]',
    // IPv6 Multicast (ff00::/8)
    '[ff00::1]',
    '[ff02::1]',
    // IPv4-mapped / translated / compatible embedding RFC 1918 / CGNAT / Multicast / Reserved
    '[::ffff:10.0.0.1]',
    '[::ffff:172.16.0.1]',
    '[::ffff:192.168.1.1]',
    '[::ffff:100.100.100.200]',
    '[::ffff:0:10.0.0.1]',
    '[::10.0.0.1]',
    '[::ffff:224.0.0.1]',
    '[::ffff:240.0.0.1]',
  ];

  for (const host of blockedHosts) {
    assert.equal(
      isBlockedMarketOrRegistryHost(host),
      true,
      `expected isBlockedMarketOrRegistryHost("${host}") to return true`,
    );
  }

  // Alternate numeric encodings normalized by WHATWG URL parser
  for (const badUrl of [
    'http://10.0.0.1/index.json',
    'http://0x0a000001/index.json',
    'http://167772161/index.json',
    'http://172.16.0.1/index.json',
    'http://192.168.1.1/index.json',
    'http://100.100.100.200/latest/meta-data/',
    'http://0x646464c8/latest/meta-data/',
    'http://[fd00:ec2::254]/latest/meta-data/',
    'http://[64:ff9b::169.254.169.254]/latest/meta-data/',
    'http://[64:ff9b:1::100.100.100.200]/latest/meta-data/',
    'http://[2002:a9fe:a9fe::1]/index.json',
    'http://[2001:0:4136:e378:8000:63bf:5601:5601]/index.json',
    'http://[fec0::1]/index.json',
    'http://[ff02::1]/index.json',
    'http://224.0.0.1/index.json',
    'http://240.0.0.1/index.json',
  ]) {
    assert.throws(
      () => validateHttpMarketUrl(badUrl),
      (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
      `expected validateHttpMarketUrl to reject "${badUrl}"`,
    );
  }

  // Boundary public IPs and domains MUST remain allowed
  const allowedHosts = [
    '1.1.1.1',
    '8.8.8.8',
    '11.0.0.1',
    '100.63.255.254',
    '100.128.0.1',
    '172.15.255.254',
    '172.32.0.1',
    '192.167.255.254',
    '192.169.0.1',
    '223.255.255.254',
    '[2606:4700:4700::1111]',
    '[2001:db8::1]',
    'registry.npmjs.org',
    'registry.npmmirror.com',
  ];
  for (const host of allowedHosts) {
    assert.equal(
      isBlockedMarketOrRegistryHost(host),
      false,
      `expected isBlockedMarketOrRegistryHost("${host}") to return false`,
    );
  }
});

// ---------------------------------------------------------------------------
// 2. normalizeDiscoverUrl keeps local/LAN LLM endpoints allowed while strictly
//    blocking cloud metadata (including embedded in NAT64/6to4/Teredo/mapped)
// ---------------------------------------------------------------------------
test('normalizeDiscoverUrl allows local/LAN LLM endpoints while strictly blocking cloud metadata and transition-embedded metadata', () => {
  // Legitimate local / LAN LLM endpoints (Ollama, vLLM, LM Studio, Tailscale LAN, etc.)
  const allowedDiscover = [
    ['http://localhost:11434/v1/', 'http://localhost:11434/v1'],
    ['http://127.0.0.1:11434/v1/', 'http://127.0.0.1:11434/v1'],
    ['http://[::1]:11434/v1', 'http://[::1]:11434/v1'],
    ['http://192.168.1.50:11434/v1/', 'http://192.168.1.50:11434/v1'],
    ['http://10.0.0.8:8000/v1', 'http://10.0.0.8:8000/v1'],
    ['http://172.16.0.12:1234/v1', 'http://172.16.0.12:1234/v1'],
    ['http://100.64.0.10:11434/v1', 'http://100.64.0.10:11434/v1'],
    ['http://[fd12:3456:789a::1]:11434/v1', 'http://[fd12:3456:789a::1]:11434/v1'],
    ['https://api.openai.com/v1/', 'https://api.openai.com/v1'],
  ];
  for (const [input, expected] of allowedDiscover) {
    assert.equal(normalizeDiscoverUrl(input), expected, `expected normalizeDiscoverUrl("${input}") to be allowed`);
  }

  // Strictly blocked cloud metadata & link-local (direct + IPv6 transition mechanisms)
  const blockedDiscover = [
    'http://169.254.169.254/latest/meta-data/',
    'http://169.254.0.1/v1',
    'http://100.100.100.200/latest/meta-data/',
    'http://0x646464c8/latest/meta-data/',
    'http://[fd00:ec2::254]/latest/meta-data/',
    'http://[fe80::1]/v1',
    'http://[febf:ffff::1]/v1',
    'http://metadata.google.internal/computeMetadata/v1/',
    'http://metadata.goog/computeMetadata/v1/',
    // IPv4-mapped / translated / compatible
    'http://[::ffff:169.254.169.254]/v1',
    'http://[::ffff:100.100.100.200]/v1',
    'http://[::ffff:0:169.254.169.254]/v1',
    'http://[::ffff:0:100.100.100.200]/v1',
    'http://[::169.254.169.254]/v1',
    'http://[::100.100.100.200]/v1',
    // NAT64 well-known & local-use
    'http://[64:ff9b::169.254.169.254]/v1',
    'http://[64:ff9b::a9fe:a9fe]/v1',
    'http://[64:ff9b::100.100.100.200]/v1',
    'http://[64:ff9b:1::169.254.169.254]/v1',
    'http://[64:ff9b:1::100.100.100.200]/v1',
    // 6to4 embedding 169.254.169.254 (a9fe:a9fe) and 100.100.100.200 (6464:64c8)
    'http://[2002:a9fe:a9fe::1]/v1',
    'http://[2002:6464:64c8::1]/v1',
    // Teredo client IPv4 (XOR 0xffff): ~a9fe = 5601; ~6464 = 9b9b, ~64c8 = 9b37
    'http://[2001:0:4136:e378:8000:63bf:5601:5601]/v1',
    'http://[2001:0:4136:e378:8000:63bf:9b9b:9b37]/v1',
    // Teredo server IPv4 embedding metadata
    'http://[2001:0:a9fe:a9fe:8000:63bf:1234:5678]/v1',
  ];
  for (const badUrl of blockedDiscover) {
    assert.equal(normalizeDiscoverUrl(badUrl), null, `expected normalizeDiscoverUrl("${badUrl}") to return null`);
  }
});

// ---------------------------------------------------------------------------
// 3. validateHttpMarketUrlWithDns: DNS lookup({ all: true }) fail-closed check
// ---------------------------------------------------------------------------
test('validateHttpMarketUrlWithDns resolves non-literal domains via lookup({ all: true }) and fails closed on any blocked IP or DNS failure', async () => {
  // Literal public IP skips DNS lookup
  let literalLookupCalled = false;
  const okIp = await validateHttpMarketUrlWithDns('https://1.1.1.1/index.json', {
    lookup: async () => {
      literalLookupCalled = true;
      return [];
    },
  });
  assert.equal(okIp, 'https://1.1.1.1/index.json');
  assert.equal(literalLookupCalled, false);

  const okIp6 = await validateHttpMarketUrlWithDns('https://[2606:4700:4700::1111]/index.json', {
    lookup: async () => {
      literalLookupCalled = true;
      return [];
    },
  });
  assert.equal(okIp6, 'https://[2606:4700:4700::1111]/index.json');
  assert.equal(literalLookupCalled, false);

  // Domain resolving exclusively to public IPs succeeds and passes { all: true }
  const lookupCalls = [];
  const okDomain = await validateHttpMarketUrlWithDns(' https://market.example.com/index.json ', {
    lookup: async (host, opts) => {
      lookupCalls.push({ host, opts });
      return [
        { address: '93.184.216.34', family: 4 },
        { address: '2606:2800:220:1:248:1893:25c8:1946', family: 6 },
      ];
    },
  });
  assert.equal(okDomain, 'https://market.example.com/index.json');
  assert.deepEqual(lookupCalls, [{ host: 'market.example.com', opts: { all: true } }]);

  // Fail-closed when ANY returned record is blocked (dual-stack / DNS rebinding / private / metadata)
  const blockedResolutions = [
    [{ address: '93.184.216.34', family: 4 }, { address: '127.0.0.1', family: 4 }],
    [{ address: '93.184.216.34', family: 4 }, { address: '10.0.0.5', family: 4 }],
    [{ address: '172.16.0.10', family: 4 }],
    [{ address: '192.168.1.1', family: 4 }],
    [{ address: '100.100.100.200', family: 4 }],
    [{ address: '169.254.169.254', family: 4 }],
    [{ address: 'fd00:ec2::254', family: 6 }],
    [{ address: 'fe80::1', family: 6 }],
    [{ address: '64:ff9b::169.254.169.254', family: 6 }],
    [{ address: '2002:a9fe:a9fe::1', family: 6 }],
    [{ address: '2001:0:4136:e378:8000:63bf:5601:5601', family: 6 }],
    [{ address: '::ffff:10.0.0.1', family: 6 }],
    [{ address: '224.0.0.1', family: 4 }],
    [{ address: '240.0.0.1', family: 4 }],
    [{ address: 'not-an-ip', family: 4 }],
    [],
  ];
  for (const records of blockedResolutions) {
    await assert.rejects(
      () => validateHttpMarketUrlWithDns('https://rebind.example.test/index.json', {
        lookup: async () => records,
      }),
      (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
      `expected DNS resolution ${JSON.stringify(records)} to be rejected`,
    );
  }

  // Fail-closed when lookup throws (ENOTFOUND / EAI_AGAIN)
  await assert.rejects(
    () => validateHttpMarketUrlWithDns('https://nxdomain.example.test/index.json', {
      lookup: async () => {
        const err = new Error('getaddrinfo ENOTFOUND nxdomain.example.test');
        err.code = 'ENOTFOUND';
        throw err;
      },
    }),
    (err) => err?.status === 400 && err?.code === 'gbridge/validation_error',
  );
});

// ---------------------------------------------------------------------------
// 4. Market & version query HTTP routes enforce DNS validation end-to-end
// ---------------------------------------------------------------------------
test('market and version query routes enforce validateHttpMarketUrlWithDns and block DNS-rebinding targets', async (t) => {
  const rpcCalls = [];
  let listedIndexes = [{ url: 'https://public-market.example.test/index.json' }];
  const gateway = {
    has: (ep) => [
      'pluginMarket/setIndexes',
      'pluginMarket/listIndexes',
      'pluginMarket/entry',
      'pluginMarket/search',
      'pluginMarket/readEntryDetail',
      'pluginManager/listVersions',
    ].includes(ep),
    async call(ep, args) {
      rpcCalls.push({ ep, args });
      if (ep === 'pluginMarket/listIndexes') return listedIndexes;
      if (ep === 'pluginMarket/setIndexes') return { ok: true, urls: args.urls };
      if (ep === 'pluginMarket/entry') return { name: args.name, version: '1.0.0' };
      if (ep === 'pluginMarket/readEntryDetail') return { status: 'found', markdown: '# ok' };
      if (ep === 'pluginMarket/search') return { items: [] };
      if (ep === 'pluginManager/listVersions') return { versions: ['1.0.0'] };
      return null;
    },
  };
  const dnsMap = {
    'public-market.example.test': [{ address: '93.184.216.34', family: 4 }],
    'private-rebind.example.test': [{ address: '93.184.216.34', family: 4 }, { address: '10.0.0.2', family: 4 }],
    'imds-rebind.example.test': [{ address: '100.100.100.200', family: 4 }],
    'ipv6-imds.example.test': [{ address: 'fd00:ec2::254', family: 6 }],
  };
  const dnsLookup = async (host) => {
    if (host in dnsMap) return dnsMap[host];
    const err = new Error(`ENOTFOUND ${host}`);
    err.code = 'ENOTFOUND';
    throw err;
  };
  const ctx = { get: () => null, logger: { warn: () => {}, debug: () => {} } };
  const srv = await startSystemServer({ gateway, ctx, dnsLookup });
  t.after(() => srv.close());

  const badTargets = [
    'https://private-rebind.example.test/index.json',
    'https://imds-rebind.example.test/index.json',
    'https://ipv6-imds.example.test/index.json',
    'https://nxdomain.example.test/index.json',
    'http://10.0.0.1/index.json',
    'http://100.100.100.200/index.json',
    'http://[fd00:ec2::254]/index.json',
  ];

  for (const target of badTargets) {
    const before = rpcCalls.length;

    const rIdx = await fetch(`${srv.baseUrl}/plugins/market/indexes`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ urls: [target] }),
    });
    assert.equal(rIdx.status, 400, `PUT /plugins/market/indexes must reject ${target}`);

    const rDetail = await fetch(`${srv.baseUrl}/plugins/market/detail`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ name: 'demo', url: target }),
    });
    assert.equal(rDetail.status, 400, `POST /plugins/market/detail must reject ${target}`);

    const rSearch = await fetch(`${srv.baseUrl}/plugins/market/search`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ query: 'demo', url: target }),
    });
    assert.equal(rSearch.status, 400, `POST /plugins/market/search must reject ${target}`);

    const enc = encodeURIComponent(target);
    const rVer1 = await fetch(`${srv.baseUrl}/plugins/bundle-versions?name=demo&registry=${enc}`);
    assert.equal(rVer1.status, 400, `GET /plugins/bundle-versions must reject ${target}`);

    const rVer2 = await fetch(`${srv.baseUrl}/plugins/bundles/demo/versions?registry=${enc}`);
    assert.equal(rVer2.status, 400, `GET /plugins/bundles/:name/versions must reject ${target}`);

    assert.equal(rpcCalls.length, before, `no upstream RPC should fire for blocked target ${target}`);
  }

  // Fallback index from pluginMarket/listIndexes is also validated with DNS
  listedIndexes = [{ url: 'https://imds-rebind.example.test/index.json' }];
  const rFallbackDetail = await fetch(`${srv.baseUrl}/plugins/market/detail`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ name: 'demo' }),
  });
  assert.equal(rFallbackDetail.status, 400);

  const rFallbackSearch = await fetch(`${srv.baseUrl}/plugins/market/search`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ query: 'demo' }),
  });
  assert.equal(rFallbackSearch.status, 400);

  // Valid public domain succeeds across all 5 routes
  listedIndexes = [{ url: 'https://public-market.example.test/index.json' }];
  const okUrl = 'https://public-market.example.test/index.json';
  assert.equal((await fetch(`${srv.baseUrl}/plugins/market/indexes`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ urls: [okUrl] }),
  })).status, 200);
  assert.equal((await fetch(`${srv.baseUrl}/plugins/market/detail`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ name: 'demo', url: okUrl }),
  })).status, 200);
  assert.equal((await fetch(`${srv.baseUrl}/plugins/market/search`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ query: 'demo', url: okUrl }),
  })).status, 200);
  assert.equal((await fetch(`${srv.baseUrl}/plugins/bundle-versions?name=demo&registry=${encodeURIComponent(okUrl)}`)).status, 200);
  assert.equal((await fetch(`${srv.baseUrl}/plugins/bundles/demo/versions?registry=${encodeURIComponent(okUrl)}`)).status, 200);
});

// ---------------------------------------------------------------------------
// 5. POST /plugins/inspect and POST /plugins/install entry validation
// ---------------------------------------------------------------------------
test('POST /plugins/inspect and POST /plugins/install validate registry, options.registry, url, and URL-shaped spec', async (t) => {
  const rpcCalls = [];
  const gateway = {
    has: () => true,
    async call(ep, args) {
      rpcCalls.push({ ep, args });
      return { ok: true, received: args };
    },
  };
  const dnsLookup = async (host) => {
    if (host === 'registry.npmjs.org' || host === 'cdn.example.test') {
      return [{ address: '104.16.25.34', family: 4 }];
    }
    if (host === 'internal.rebind.test') {
      return [{ address: '192.168.10.20', family: 4 }];
    }
    throw Object.assign(new Error(`ENOTFOUND ${host}`), { code: 'ENOTFOUND' });
  };
  const ctx = { get: () => null, logger: { warn: () => {}, debug: () => {} } };
  const srv = await startSystemServer({ gateway, ctx, dnsLookup });
  t.after(() => srv.close());

  const badPayloads = [
    // body.registry
    { spec: 'demo-plugin', registry: 'http://127.0.0.1:4873' },
    { spec: 'demo-plugin', registry: 'http://10.0.0.1:4873' },
    { spec: 'demo-plugin', registry: 'http://100.100.100.200/' },
    { spec: 'demo-plugin', registry: 'http://[fd00:ec2::254]/' },
    { spec: 'demo-plugin', registry: 'https://internal.rebind.test/' },
    { spec: 'demo-plugin', registry: 'file:///etc/passwd' },
    { spec: 'demo-plugin', registry: 12345 },
    // body.options.registry
    { spec: 'demo-plugin', options: { registry: 'http://169.254.169.254/latest/meta-data/' } },
    { spec: 'demo-plugin', options: { registry: 'http://192.168.1.1:4873' } },
    { spec: 'demo-plugin', options: { registry: 'https://internal.rebind.test/' } },
    { spec: 'demo-plugin', options: { registry: 'https://user:pass@registry.npmjs.org' } },
    // body.url
    { spec: 'demo-plugin', url: 'http://172.16.0.1/pkg.tgz' },
    { spec: 'demo-plugin', url: 'http://[64:ff9b::169.254.169.254]/pkg.tgz' },
    { spec: 'demo-plugin', url: 'https://internal.rebind.test/pkg.tgz' },
    { spec: 'demo-plugin', url: 'file:///tmp/evil.tgz' },
    // URL-shaped body.spec
    { spec: 'http://127.0.0.1:8080/evil.tgz' },
    { spec: 'http://169.254.169.254/latest/meta-data/' },
    { spec: 'http://100.100.100.200/latest/meta-data/' },
    { spec: 'http://[fd00:ec2::254]/evil.tgz' },
    { spec: 'https://internal.rebind.test/evil.tgz' },
    { spec: 'file:///etc/passwd' },
    { spec: 'FILE:///etc/passwd' },
    { spec: 'git+http://10.0.0.1/repo.git' },
    { spec: 'ftp://registry.npmjs.org/pkg.tgz' },
    { spec: '//169.254.169.254/evil.tgz' },
    { spec: 'demo-plugin\r\nX-Injected: 1' },
  ];

  for (const endpoint of ['/plugins/inspect', '/plugins/install']) {
    for (const payload of badPayloads) {
      const before = rpcCalls.length;
      const resp = await fetch(`${srv.baseUrl}${endpoint}`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(payload),
      });
      assert.equal(
        resp.status,
        400,
        `expected ${endpoint} to reject ${JSON.stringify(payload)} with 400, got ${resp.status}`,
      );
      assert.equal((await resp.json())?.error?.code, 'gbridge/validation_error');
      assert.equal(rpcCalls.length, before, `gateway must not be called on ${endpoint} for ${JSON.stringify(payload)}`);
    }
  }

  // Legitimate package specs and public registry / tarball URLs succeed on both endpoints
  const goodPayloads = [
    { spec: 'dsh-gbridge' },
    { spec: '@deepseek-ai/dsh-demo@1.2.3', options: { registry: ' https://registry.npmjs.org ' } },
    { spec: 'https://cdn.example.test/pkgs/demo-1.0.0.tgz', registry: 'https://registry.npmjs.org' },
  ];
  for (const endpoint of ['/plugins/inspect', '/plugins/install']) {
    for (const payload of goodPayloads) {
      const resp = await fetch(`${srv.baseUrl}${endpoint}`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(payload),
      });
      assert.equal(resp.status, 200, `expected ${endpoint} to allow ${JSON.stringify(payload)}`);
    }
  }
  const lastInstall = rpcCalls.filter((c) => c.ep === 'pluginManager/installBundle');
  assert.equal(lastInstall[1]?.args?.options?.registry, 'https://registry.npmjs.org');
  assert.equal(lastInstall[2]?.args?.spec, 'https://cdn.example.test/pkgs/demo-1.0.0.tgz');
});
