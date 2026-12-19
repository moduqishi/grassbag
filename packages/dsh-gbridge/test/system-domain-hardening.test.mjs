import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { Router, sendError, sendJson } from '../lib/http-util.js';
import {
  normalizeDiscoverUrl,
  registerSystemDomain,
  resolveBundleDirectory,
  resolveBundlePackageAsync,
  validateHttpMarketUrl,
} from '../lib/domains/system.js';

async function startSystemServer({ gateway, ctx }) {
  const router = new Router();
  registerSystemDomain(router, { ctx, gateway });
  const peer = { id: 'p-hardening', signal: new AbortController().signal };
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
// 1. POST /providers/discover: field whitelist, URL SSRF/userinfo, apiKeyEnv
// ---------------------------------------------------------------------------
test('normalizeDiscoverUrl rejects userinfo, link-local, and cloud metadata addresses while allowing valid hosts', () => {
  // Reject userinfo
  assert.equal(normalizeDiscoverUrl('https://user:pass@api.openai.com/v1'), null);
  assert.equal(normalizeDiscoverUrl('https://user@api.openai.com/v1'), null);
  assert.equal(normalizeDiscoverUrl('https://:secret@api.openai.com/v1'), null);

  // Reject IPv4 link-local / cloud metadata (169.254.0.0/16) and alternate encodings
  assert.equal(normalizeDiscoverUrl('http://169.254.169.254/latest/meta-data/'), null);
  assert.equal(normalizeDiscoverUrl('http://169.254.0.1/v1'), null);
  assert.equal(normalizeDiscoverUrl('http://0xa9fea9fe/latest/meta-data/'), null);
  assert.equal(normalizeDiscoverUrl('http://2852039166/latest/meta-data/'), null);
  assert.equal(normalizeDiscoverUrl('http://metadata.google.internal/computeMetadata/v1/'), null);

  // Reject IPv6 link-local (fe80::/10)
  assert.equal(normalizeDiscoverUrl('http://[fe80::1]/v1'), null);
  assert.equal(normalizeDiscoverUrl('http://[febf:ffff::1]/v1'), null);

  // Reject IPv4-mapped / translated / compatible IPv6 forms of 169.254.0.0/16
  assert.equal(normalizeDiscoverUrl('http://[::ffff:169.254.169.254]/v1'), null);
  assert.equal(normalizeDiscoverUrl('http://[::ffff:a9fe:a9fe]/v1'), null);
  assert.equal(normalizeDiscoverUrl('http://[0:0:0:0:0:ffff:169.254.169.254]/v1'), null);
  assert.equal(normalizeDiscoverUrl('http://[::ffff:0:169.254.169.254]/v1'), null);
  assert.equal(normalizeDiscoverUrl('http://[::169.254.169.254]/v1'), null);

  // Allow legitimate external and local loopback LLM endpoints
  assert.equal(normalizeDiscoverUrl('https://api.openai.com/v1/'), 'https://api.openai.com/v1');
  assert.equal(normalizeDiscoverUrl('http://127.0.0.1:11434/v1/'), 'http://127.0.0.1:11434/v1');
  assert.equal(normalizeDiscoverUrl('http://[::1]:11434/v1'), 'http://[::1]:11434/v1');
});

test('POST /providers/discover prunes non-allowlisted request fields, blocks unsafe URLs, and tightens empty-baseURL apiKeyEnv auth', async (t) => {
  const discoverCalls = [];
  const secrets = {
    OPENAI_API_KEY: 'sk-openai-stored',
    DEEPSEEK_API_KEY: 'sk-deepseek-stored',
    CORP_SECRET_KEY: 'sk-corp-stored',
  };
  const gateway = {
    has: (ep) => ep === 'llm/discoverModels' || ep === 'settings/describe',
    async call(ep, args) {
      if (ep === 'settings/describe') {
        return {
          namespaces: [
            {
              ns: 'llm-deepseek',
              value: {
                apiKeyEnv: 'DEEPSEEK_API_KEY',
                baseURL: 'https://custom-ds.internal.example/v1',
              },
            },
            {
              ns: 'llm-pi-ai',
              value: {
                providers: {
                  'corp-relay': {
                    baseURL: 'https://relay.corp.example/v1',
                    apiKeyEnv: 'CORP_SECRET_KEY',
                  },
                },
              },
            },
          ],
        };
      }
      if (ep === 'llm/discoverModels') {
        discoverCalls.push(args);
        return [{ id: 'test-model' }];
      }
      throw new Error(`unexpected endpoint ${ep}`);
    },
  };
  const ctx = {
    get: (k) => (k === 'credentials' ? { resolve: async (ref) => secrets[ref] ?? null } : null),
    logger: { warn: () => {}, debug: () => {} },
  };
  const srv = await startSystemServer({ gateway, ctx });
  t.after(() => srv.close());

  const postDiscover = async (payload) => {
    const resp = await fetch(`${srv.baseUrl}/providers/discover`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(payload),
    });
    return { status: resp.status, json: await resp.json() };
  };

  // 1a. Strict whitelist pruning on body.request drops url/endpoint/headers/etc.
  const pruned = await postDiscover({
    skipAutoComplete: true,
    request: {
      provider: 'openai',
      baseURL: 'https://api.openai.com/v1/',
      api: 'openai-completions',
      apiKey: 'sk-explicit',
      url: 'https://evil.example/hijack',
      endpoint: 'https://evil.example/models',
      headers: { authorization: 'Bearer evil' },
      proxy: 'http://127.0.0.1:9999',
    },
  });
  assert.equal(pruned.status, 200);
  assert.deepEqual(discoverCalls.at(-1)?.request, {
    provider: 'openai',
    baseURL: 'https://api.openai.com/v1',
    api: 'openai-completions',
    apiKey: 'sk-explicit',
  });

  // 1b. Rejects userinfo & link-local/cloud-metadata URLs with 400
  for (const badUrl of [
    'https://user:pass@api.openai.com/v1',
    'http://169.254.169.254/latest/meta-data/',
    'http://[fe80::1]/v1',
    'http://[::ffff:169.254.169.254]/v1',
    'http://[::ffff:a9fe:a9fe]/v1',
  ]) {
    const before = discoverCalls.length;
    const r = await postDiscover({ skipAutoComplete: true, request: { baseURL: badUrl } });
    assert.equal(r.status, 400, `expected 400 for ${badUrl}`);
    assert.equal(r.json?.error?.code, 'gbridge/invalid_base_url');
    assert.equal(discoverCalls.length, before);
  }

  // 1c. Empty baseURL + arbitrary apiKeyEnv without matching provider MUST be rejected (403)
  for (const payload of [
    { skipAutoComplete: true, apiKeyEnv: 'CORP_SECRET_KEY' },
    { skipAutoComplete: true, apiKeyEnv: 'CORP_SECRET_KEY', request: { provider: 'unmatched-provider' } },
    { skipAutoComplete: true, apiKeyEnv: 'OPENAI_API_KEY', request: { provider: 'evil-provider' } },
    { skipAutoComplete: true, settingsNs: 'llm-pi-ai', apiKeyEnv: 'DEEPSEEK_API_KEY' },
  ]) {
    const before = discoverCalls.length;
    const r = await postDiscover(payload);
    assert.equal(r.status, 403, `expected 403 for ${JSON.stringify(payload)}`);
    assert.equal(r.json?.error?.code, 'gbridge/credential_base_url_mismatch');
    assert.equal(discoverCalls.length, before);
  }

  // 1d. Empty baseURL + whitelisted built-in provider succeeds and injects stored key
  const builtinOk = await postDiscover({
    skipAutoComplete: true,
    apiKeyEnv: 'OPENAI_API_KEY',
    request: { provider: 'openai' },
  });
  assert.equal(builtinOk.status, 200);
  assert.equal(discoverCalls.at(-1)?.request?.apiKey, 'sk-openai-stored');

  // 1e. Empty baseURL + exact match against saved provider config succeeds and injects stored key
  const savedProvOk = await postDiscover({
    skipAutoComplete: true,
    apiKeyEnv: 'CORP_SECRET_KEY',
    request: { provider: 'corp-relay' },
  });
  assert.equal(savedProvOk.status, 200);
  assert.equal(discoverCalls.at(-1)?.request?.apiKey, 'sk-corp-stored');

  // 1f. Empty baseURL + exact match against root namespace config succeeds and injects stored key
  const savedRootOk = await postDiscover({
    skipAutoComplete: true,
    settingsNs: 'llm-deepseek',
    apiKeyEnv: 'DEEPSEEK_API_KEY',
  });
  assert.equal(savedRootOk.status, 200);
  assert.equal(discoverCalls.at(-1)?.request?.apiKey, 'sk-deepseek-stored');
});

// ---------------------------------------------------------------------------
// 2. Shared validateHttpMarketUrl across detail / search / indexes routes
// ---------------------------------------------------------------------------
test('validateHttpMarketUrl uniformly protects /plugins/market/detail, /plugins/market/search, and /plugins/market/indexes', async (t) => {
  assert.equal(validateHttpMarketUrl(' https://market.example.com/index.json '), 'https://market.example.com/index.json');
  assert.throws(() => validateHttpMarketUrl('file:///etc/passwd'), /http 或 https/);
  assert.throws(() => validateHttpMarketUrl('javascript:alert(1)'), /http 或 https/);
  assert.throws(() => validateHttpMarketUrl('not-a-valid-url'), /无效的插件市场索引 URL/);

  const rpcCalls = [];
  const gateway = {
    has: (ep) => [
      'pluginMarket/setIndexes',
      'pluginMarket/entry',
      'pluginMarket/search',
      'pluginMarket/readEntryDetail',
    ].includes(ep),
    async call(ep, args) {
      rpcCalls.push({ ep, args });
      if (ep === 'pluginMarket/setIndexes') return { ok: true, urls: args.urls };
      if (ep === 'pluginMarket/entry') return { name: args.name, version: '1.0.0' };
      if (ep === 'pluginMarket/readEntryDetail') return { status: 'found', markdown: '# ok' };
      if (ep === 'pluginMarket/search') return { items: [] };
      return null;
    },
  };
  const ctx = { get: () => null, logger: { warn: () => {}, debug: () => {} } };
  const srv = await startSystemServer({ gateway, ctx });
  t.after(() => srv.close());

  const badUrls = [
    'file:///etc/passwd',
    'javascript:alert(1)',
    'ftp://market.example.com/index.json',
    'not a url',
  ];

  for (const badUrl of badUrls) {
    const before = rpcCalls.length;

    const rDetail = await fetch(`${srv.baseUrl}/plugins/market/detail`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ name: 'demo-plugin', url: badUrl }),
    });
    assert.equal(rDetail.status, 400, `/plugins/market/detail must reject ${badUrl}`);
    assert.equal((await rDetail.json())?.error?.code, 'gbridge/validation_error');

    const rSearch = await fetch(`${srv.baseUrl}/plugins/market/search`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ query: 'demo', url: badUrl }),
    });
    assert.equal(rSearch.status, 400, `/plugins/market/search must reject ${badUrl}`);
    assert.equal((await rSearch.json())?.error?.code, 'gbridge/validation_error');

    const rIndexes = await fetch(`${srv.baseUrl}/plugins/market/indexes`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ urls: [badUrl] }),
    });
    assert.equal(rIndexes.status, 400, `/plugins/market/indexes must reject ${badUrl}`);
    assert.equal((await rIndexes.json())?.error?.code, 'gbridge/validation_error');

    assert.equal(rpcCalls.length, before, `no upstream RPC should be invoked for invalid URL ${badUrl}`);
  }

  // Valid https URL succeeds on all three routes
  const okDetail = await fetch(`${srv.baseUrl}/plugins/market/detail`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ name: 'demo-plugin', url: 'https://market.example.com/index.json' }),
  });
  assert.equal(okDetail.status, 200);

  const okSearch = await fetch(`${srv.baseUrl}/plugins/market/search`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ query: 'demo', url: 'https://market.example.com/index.json' }),
  });
  assert.equal(okSearch.status, 200);

  const okIndexes = await fetch(`${srv.baseUrl}/plugins/market/indexes`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ urls: ['https://market.example.com/index.json'] }),
  });
  assert.equal(okIndexes.status, 200);
});

// ---------------------------------------------------------------------------
// 3. POST /plugins/market/search npm fallback: redirect:error, Content-Type, 1 MiB cap
// ---------------------------------------------------------------------------
test('POST /plugins/market/search npm fallback enforces redirect:error, JSON Content-Type, and 1 MiB streaming cap', async (t) => {
  const gateway = {
    has: () => false,
    async call() {
      throw new Error('should not call gateway');
    },
  };
  const ctx = { get: () => null, logger: { warn: () => {}, debug: () => {} } };
  const srv = await startSystemServer({ gateway, ctx });
  t.after(() => srv.close());

  const originalFetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = originalFetch; });

  const callSearch = async () => {
    const resp = await originalFetch(`${srv.baseUrl}/plugins/market/search`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ query: 'dsh-plugin' }),
    });
    assert.equal(resp.status, 200);
    return resp.json();
  };

  // 3a. Passes redirect: 'error' and rejects non-JSON Content-Type
  const seenOpts = [];
  let bodyCancelled = 0;
  globalThis.fetch = async (url, opts) => {
    seenOpts.push({ url: String(url), redirect: opts?.redirect });
    const stream = new ReadableStream({
      start(controller) {
        controller.enqueue(new TextEncoder().encode('<html><body>oops</body></html>'));
        controller.close();
      },
      cancel() {
        bodyCancelled += 1;
      },
    });
    return new Response(stream, {
      status: 200,
      headers: { 'content-type': 'text/html; charset=utf-8' },
    });
  };
  const badCtRes = await callSearch();
  assert.equal(badCtRes.result.source, 'npm-registry');
  assert.deepEqual(badCtRes.result.items, []);
  assert.match(badCtRes.result.error, /非预期的响应类型/);
  assert.ok(seenOpts.length >= 1);
  assert.equal(seenOpts.every((o) => o.redirect === 'error'), true);
  assert.ok(bodyCancelled >= 1);

  // 3b. Enforces 1 MiB streaming byte cap without Content-Length and cancels reader early
  let chunksPulled = 0;
  let streamCancelled = 0;
  globalThis.fetch = async (_url, opts) => {
    assert.equal(opts?.redirect, 'error');
    const chunk = new Uint8Array(256 * 1024); // 256 KiB per chunk
    chunk.fill(0x20);
    const stream = new ReadableStream({
      pull(controller) {
        chunksPulled += 1;
        if (chunksPulled > 20) {
          controller.close();
          return;
        }
        controller.enqueue(chunk);
      },
      cancel() {
        streamCancelled += 1;
      },
    });
    return new Response(stream, {
      status: 200,
      headers: { 'content-type': 'application/json; charset=utf-8' },
    });
  };
  const oversizedRes = await callSearch();
  assert.equal(oversizedRes.result.source, 'npm-registry');
  assert.deepEqual(oversizedRes.result.items, []);
  assert.match(oversizedRes.result.error, /1048576/);
  assert.ok(streamCancelled >= 1, 'oversized stream must be cancelled');
  assert.ok(chunksPulled <= 12, `expected early abort across 2 registries, pulled ${chunksPulled} chunks`);

  // 3c. Accepts valid JSON response within 1 MiB limit
  globalThis.fetch = async (_url, opts) => {
    assert.equal(opts?.redirect, 'error');
    return new Response(
      JSON.stringify({
        objects: [{ package: { name: '@deepseek-ai/dsh-demo', version: '1.2.3', description: 'demo' } }],
      }),
      { status: 200, headers: { 'content-type': 'application/json; charset=utf-8' } },
    );
  };
  const okRes = await callSearch();
  assert.equal(okRes.result.source, 'npm-registry');
  assert.equal(okRes.result.items.length, 1);
  assert.equal(okRes.result.items[0].name, '@deepseek-ai/dsh-demo');
});

// ---------------------------------------------------------------------------
// 4. NUL & ASCII control character blocking in bundle resolution & detail-file
// ---------------------------------------------------------------------------
test('resolveBundleDirectory, resolveBundlePackageAsync, and GET /plugins/detail-file block NUL and ASCII control chars with 400', async (t) => {
  const tmpRoot = mkdtempSync(join(tmpdir(), 'gb-sys-hardening-'));
  t.after(() => rmSync(tmpRoot, { recursive: true, force: true }));

  const nmDir = join(tmpRoot, 'node_modules');
  const bundleDir = join(nmDir, 'demo-plugin');
  mkdirSync(bundleDir, { recursive: true });
  writeFileSync(join(bundleDir, 'package.json'), JSON.stringify({ name: 'demo-plugin', version: '1.0.0' }));
  writeFileSync(join(bundleDir, 'README.md'), '# Demo');
  writeFileSync(join(bundleDir, 'asset.txt'), 'hello-safe-asset');

  // Direct helper checks: NUL and control characters return null without throwing
  for (const badName of ['demo-plugin\0', 'demo\x00plugin', 'demo\nplugin', 'demo\rplugin', 'demo\x1fplugin', 'demo\x7fplugin']) {
    assert.equal(resolveBundleDirectory(badName, [nmDir]), null);
    assert.equal(await resolveBundlePackageAsync(badName, [nmDir]), null);
  }
  assert.equal(resolveBundleDirectory('demo-plugin', [nmDir]), bundleDir);
  const resolvedPkg = await resolveBundlePackageAsync('demo-plugin', [nmDir]);
  assert.equal(resolvedPkg?.bundleDir, bundleDir);

  const gateway = { has: () => false, async call() { return null; } };
  const ctx = {
    get: (k) => (k === 'profileContext' ? { dir: tmpRoot } : null),
    logger: { warn: () => {}, debug: () => {} },
  };
  const srv = await startSystemServer({ gateway, ctx });
  t.after(() => srv.close());

  // NUL (%00) and ASCII control characters (%0a, %0d, %1f, %7f) in bundle, document, and path must return 400
  const invalidQueries = [
    'bundle=demo-plugin%00&path=asset.txt',
    'bundle=demo-plugin%0a&path=asset.txt',
    'bundle=demo%1fplugin&path=asset.txt',
    'bundle=demo-plugin&document=README.md%00&path=asset.txt',
    'bundle=demo-plugin&document=README%0d.md&path=asset.txt',
    'bundle=demo-plugin&path=asset.txt%00',
    'bundle=demo-plugin&path=asset%0a.txt',
    'bundle=demo-plugin&path=asset%7f.txt',
  ];
  for (const qs of invalidQueries) {
    const resp = await fetch(`${srv.baseUrl}/plugins/detail-file?${qs}`);
    assert.equal(resp.status, 400, `expected 400 for query ${qs}, got ${resp.status}`);
    const json = await resp.json();
    assert.equal(json?.error?.code, 'gbridge/validation_error');
  }

  // Also check /plugins/bundle-detail with NUL/control chars returns 400
  const badDetail = await fetch(`${srv.baseUrl}/plugins/bundle-detail?name=demo-plugin%00`);
  assert.equal(badDetail.status, 400);
  assert.equal((await badDetail.json())?.error?.code, 'gbridge/validation_error');

  // Normal request succeeds with 200
  const okResp = await fetch(`${srv.baseUrl}/plugins/detail-file?bundle=demo-plugin&document=README.md&path=asset.txt`);
  assert.equal(okResp.status, 200);
  assert.equal(await okResp.text(), 'hello-safe-asset');
});
