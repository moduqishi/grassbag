import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer, request as httpRequest } from 'node:http';
import { createGbridgeCore, PREFIX } from '../lib/index.js';

const EXPECTED_SANDBOX_CSP = 'sandbox allow-scripts allow-forms allow-popups allow-modals allow-downloads';

function closeHttpServer(server) {
  server.closeAllConnections?.();
  if (!server.listening) return Promise.resolve();
  return new Promise((resolve) => server.close(() => resolve()));
}

function rawReq(port, path, { method = 'GET', cookie = 'dsh-auth=ok', headers = {} } = {}) {
  return new Promise((resolve, reject) => {
    const req = httpRequest(
      {
        host: '127.0.0.1',
        port,
        path: `${PREFIX}${path}`,
        method,
        headers: { cookie, ...headers },
        agent: false,
      },
      (res) => {
        const chunks = [];
        res.on('error', reject);
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const body = Buffer.concat(chunks);
          let json = null;
          if ((res.headers['content-type'] || '').includes('application/json')) {
            try {
              json = JSON.parse(body.toString('utf8'));
            } catch {
              json = null;
            }
          }
          resolve({ status: res.statusCode, headers: res.headers, body, json });
        });
      },
    );
    req.on('error', reject);
    req.end();
  });
}

function createBridgeServer(t, { webServer = { host: '127.0.0.1', port: 3080 } } = {}) {
  const ctx = {
    get: (k) => ({
      typertGateway: {
        claimsEndpoint: () => false,
        collectSrcClaims: () => [],
        operatorPeer: () => ({ id: 'op' }),
        dispatchRpc: async () => ({ ok: false, error: { code: 'unsupported', message: 'unsupported' } }),
      },
      typert: { local: { list: () => [] } },
      connection: { admit: () => ({ peer: { id: 'op' } }) },
      webServer,
      workspaceRegistry: { list: () => [] },
    })[k],
    logger: { warn: () => {}, debug: () => {} },
  };
  const core = createGbridgeCore(ctx, { bootId: 'boot-port-preview-r40-test' });
  const server = createServer((req, res) => core.handleHttp(req, res, { mode: 'webServer' }));
  t.after(async () => {
    core.dispose();
    await closeHttpServer(server);
  });
  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => {
      resolve({ core, server, port: server.address().port });
    });
  });
}

test('port preview proxy enforces sandbox CSP (without allow-same-origin) and no-referrer on HTML/SVG responses', async (t) => {
  const upstream = createServer((req, res) => {
    if (req.url === '/index.html') {
      // Upstream attempts to override CSP with allow-same-origin and permissive Referrer-Policy
      res.writeHead(200, {
        'content-type': 'text/html; charset=utf-8',
        'content-security-policy': 'sandbox allow-same-origin allow-scripts',
        'referrer-policy': 'unsafe-url',
      });
      res.end('<!doctype html><script>fetch("/gbridge/v1/meta")</script>');
      return;
    }
    if (req.url === '/icon.svg') {
      res.writeHead(200, {
        'content-type': 'image/svg+xml',
        'content-security-policy': "default-src *",
      });
      res.end('<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>');
      return;
    }
    res.writeHead(404, { 'content-type': 'text/plain' });
    res.end('not found');
  });
  await new Promise((r) => upstream.listen(0, '127.0.0.1', r));
  t.after(() => closeHttpServer(upstream));
  const upstreamPort = upstream.address().port;
  const { port: bridgePort } = await createBridgeServer(t);

  for (const path of [`/preview/${upstreamPort}/index.html`, `/preview/${upstreamPort}/icon.svg`]) {
    const res = await rawReq(bridgePort, path);
    assert.equal(res.status, 200);
    assert.equal(res.headers['content-security-policy'], EXPECTED_SANDBOX_CSP);
    assert.equal(
      String(res.headers['content-security-policy'] || '').includes('allow-same-origin'),
      false,
      'sandbox CSP must never include allow-same-origin',
    );
    assert.equal(res.headers['referrer-policy'], 'no-referrer');
  }
});

test('port preview proxy preserves raw percent-encoded path segments and blocks path/query smuggling', async (t) => {
  const seenUrls = [];
  const upstream = createServer((req, res) => {
    seenUrls.push(req.url);
    const parsed = new URL(req.url, 'http://localhost');
    res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
    res.end(
      JSON.stringify({
        rawUrl: req.url,
        pathname: parsed.pathname,
        search: parsed.search,
        adminParam: parsed.searchParams.get('admin'),
        viewParam: parsed.searchParams.get('view'),
        tokenParam: parsed.searchParams.get('__gb_token'),
      }),
    );
  });
  await new Promise((r) => upstream.listen(0, '127.0.0.1', r));
  t.after(() => closeHttpServer(upstream));
  const upstreamPort = upstream.address().port;
  const { port: bridgePort } = await createBridgeServer(t);

  // 1. %20 must remain percent-encoded so upstream request does not fail with ERR_UNESCAPED_CHARACTERS
  const spaceRes = await rawReq(bridgePort, `/preview/${upstreamPort}/hello%20world/file%20name.txt`);
  assert.equal(spaceRes.status, 200);
  assert.equal(spaceRes.json?.rawUrl, '/hello%20world/file%20name.txt');
  assert.equal(spaceRes.json?.pathname, '/hello%20world/file%20name.txt');

  // 2. %3F must NOT be decoded into '?' to smuggle query parameters; __gb_token must still be stripped
  const querySmuggleRes = await rawReq(
    bridgePort,
    `/preview/${upstreamPort}/items/a%3Fadmin=1?view=safe&__gb_token=secret-token`,
  );
  assert.equal(querySmuggleRes.status, 200);
  assert.equal(querySmuggleRes.json?.rawUrl, '/items/a%3Fadmin=1?view=safe');
  assert.equal(querySmuggleRes.json?.pathname, '/items/a%3Fadmin=1');
  assert.equal(querySmuggleRes.json?.search, '?view=safe');
  assert.equal(querySmuggleRes.json?.adminParam, null);
  assert.equal(querySmuggleRes.json?.viewParam, 'safe');
  assert.equal(querySmuggleRes.json?.tokenParam, null);

  // 3. %23 must NOT be decoded into '#' to truncate path/query
  const hashSmuggleRes = await rawReq(bridgePort, `/preview/${upstreamPort}/items/a%23frag?view=ok`);
  assert.equal(hashSmuggleRes.status, 200);
  assert.equal(hashSmuggleRes.json?.rawUrl, '/items/a%23frag?view=ok');
  assert.equal(hashSmuggleRes.json?.pathname, '/items/a%23frag');
  assert.equal(hashSmuggleRes.json?.viewParam, 'ok');

  // 4. %2F must remain encoded so path segment boundaries are not altered
  const slashRes = await rawReq(bridgePort, `/preview/${upstreamPort}/files/a%2Fb`);
  assert.equal(slashRes.status, 200);
  assert.equal(slashRes.json?.rawUrl, '/files/a%2Fb');

  // 5. Trailing slash and root path preserved
  const dirRes = await rawReq(bridgePort, `/preview/${upstreamPort}/dir/`);
  assert.equal(dirRes.status, 200);
  assert.equal(dirRes.json?.rawUrl, '/dir/');

  const rootRes = await rawReq(bridgePort, `/preview/${upstreamPort}`);
  assert.equal(rootRes.status, 200);
  assert.equal(rootRes.json?.rawUrl, '/');

  // 6. Percent-encoded control chars in path are still rejected with 400 validation_error
  const beforeCount = seenUrls.length;
  const ctrlRes = await rawReq(bridgePort, `/preview/${upstreamPort}/bad%0d%0aInjected:%201`);
  assert.equal(ctrlRes.status, 400);
  assert.equal(ctrlRes.json?.error?.code, 'gbridge/validation_error');
  assert.equal(seenUrls.length, beforeCount, 'upstream must not be contacted for control char paths');
});

test('port preview proxy blocks ownWebPort resolved via getOrigin(), url, and address()', async (t) => {
  let upstreamHits = 0;
  const target = createServer((_req, res) => {
    upstreamHits += 1;
    res.writeHead(200, { 'content-type': 'text/plain' });
    res.end('should-not-proxy-self');
  });
  await new Promise((r) => target.listen(0, '127.0.0.1', r));
  t.after(() => closeHttpServer(target));
  const ownPort = target.address().port;

  const variants = [
    { name: 'getOrigin()', webServer: { getOrigin: () => `http://127.0.0.1:${ownPort}` } },
    { name: 'url', webServer: { url: `http://127.0.0.1:${ownPort}` } },
    { name: 'address()', webServer: { address: () => ({ address: '127.0.0.1', port: ownPort }) } },
  ];

  for (const variant of variants) {
    const { port: bridgePort } = await createBridgeServer(t, { webServer: variant.webServer });

    const previewRes = await rawReq(bridgePort, `/preview/${ownPort}/`);
    assert.equal(previewRes.status, 403, `expected 403 for ownWebPort via ${variant.name}`);
    assert.equal(
      previewRes.json?.error?.code,
      'gbridge/preview_self_forbidden',
      `expected preview_self_forbidden via ${variant.name}`,
    );

    const portsRes = await rawReq(bridgePort, '/ports');
    assert.equal(portsRes.status, 200);
    const listedPorts = (portsRes.json?.ports ?? []).map((p) => p.port);
    assert.equal(
      listedPorts.includes(ownPort),
      false,
      `ownWebPort via ${variant.name} must be excluded from /ports`,
    );
  }
  assert.equal(upstreamHits, 0, 'self-proxied webServer port must never receive upstream requests');
});

test('port preview proxy sanitizes control characters in forwarded request headers', async (t) => {
  let capturedHeaders = null;
  const upstream = createServer((req, res) => {
    capturedHeaders = { ...req.headers };
    res.writeHead(200, { 'content-type': 'text/plain' });
    res.end('hdr-ok');
  });
  await new Promise((r) => upstream.listen(0, '127.0.0.1', r));
  t.after(() => closeHttpServer(upstream));
  const upstreamPort = upstream.address().port;
  const { port: bridgePort } = await createBridgeServer(t);

  const res = await rawReq(bridgePort, `/preview/${upstreamPort}/check-headers`, {
    headers: {
      accept: 'text/html\t, application/xhtml+xml',
      'accept-language': 'zh-CN\t;q=0.9',
      'user-agent': 'PreviewTest\tAgent/1.0',
      'cache-control': '\t\t',
    },
  });
  assert.equal(res.status, 200);
  assert.ok(capturedHeaders, 'upstream should have received request');
  assert.equal(capturedHeaders.accept, 'text/html, application/xhtml+xml');
  assert.equal(capturedHeaders['accept-language'], 'zh-CN;q=0.9');
  assert.equal(capturedHeaders['user-agent'], 'PreviewTestAgent/1.0');
  assert.equal(capturedHeaders['cache-control'], undefined, 'control-only header must be omitted');
  for (const hdr of ['accept', 'accept-language', 'user-agent']) {
    assert.equal(/[\x00-\x1f\x7f]/.test(capturedHeaders[hdr] || ''), false, `${hdr} must not contain control chars`);
  }
});
