import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer, request as httpRequest } from 'node:http';
import { createGbridgeCore, PREFIX } from '../lib/index.js';

function rawReq(port, path, { method = 'GET', cookie = 'dsh-auth=ok' } = {}) {
  return new Promise((resolve, reject) => {
    const req = httpRequest(
      {
        host: '127.0.0.1',
        port,
        path: `${PREFIX}${path}`,
        method,
        headers: { cookie },
      },
      (res) => {
        const chunks = [];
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

function createBridgeServer(t) {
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
      webServer: { host: '127.0.0.1', port: 3080 },
      workspaceRegistry: { list: () => [] },
    })[k],
    logger: { warn: () => {}, debug: () => {} },
  };
  const core = createGbridgeCore(ctx, { bootId: 'boot-port-preview-test' });
  const server = createServer((req, res) => core.handleHttp(req, res, { mode: 'webServer' }));
  t.after(() => {
    core.dispose();
    server.closeAllConnections?.();
    server.close();
  });
  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => {
      resolve({ core, server, port: server.address().port });
    });
  });
}

test('port preview proxy rejects >24MiB chunked and fixed-length upstream responses with 413 without truncated 200 race', async (t) => {
  const upstream = createServer((req, res) => {
    if (req.url === '/ok') {
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' });
      res.end('preview-ok');
      return;
    }
    if (req.url === '/huge-declared') {
      res.writeHead(200, {
        'content-type': 'application/octet-stream',
        'content-length': String(25 * 1024 * 1024),
      });
      res.write(Buffer.alloc(1024, 0x41));
      res.end();
      return;
    }
    if (req.url === '/huge-chunked') {
      // Omit content-length so Node sends Transfer-Encoding: chunked,
      // forcing handlePortPreviewProxy's streaming data handler to enforce the 24MiB cap.
      res.writeHead(200, { 'content-type': 'application/octet-stream' });
      const chunk = Buffer.alloc(1024 * 1024, 0x42); // 1 MiB
      let sent = 0;
      const pushMore = () => {
        if (res.destroyed || res.writableEnded) return;
        while (sent < 25) {
          sent += 1;
          const ok = res.write(chunk);
          if (!ok) {
            res.once('drain', pushMore);
            return;
          }
        }
        res.end();
      };
      pushMore();
      return;
    }
    res.writeHead(404);
    res.end('not found');
  });
  await new Promise((r) => upstream.listen(0, '127.0.0.1', r));
  t.after(() => {
    upstream.closeAllConnections?.();
    upstream.close();
  });
  const upstreamPort = upstream.address().port;

  const { port: bridgePort } = await createBridgeServer(t);

  // 1. Normal response succeeds
  const okRes = await rawReq(bridgePort, `/preview/${upstreamPort}/ok`);
  assert.equal(okRes.status, 200);
  assert.equal(okRes.body.toString('utf8'), 'preview-ok');

  // 2. Oversize chunked response (>24MiB) fails cleanly with 413, never truncated 200
  const chunkedRes = await rawReq(bridgePort, `/preview/${upstreamPort}/huge-chunked`);
  assert.equal(chunkedRes.status, 413);
  assert.equal(chunkedRes.json?.error?.code, 'gbridge/preview_response_too_large');

  // 3. Oversize declared Content-Length (>24MiB) fails cleanly with 413
  const declaredRes = await rawReq(bridgePort, `/preview/${upstreamPort}/huge-declared`);
  assert.equal(declaredRes.status, 413);
  assert.equal(declaredRes.json?.error?.code, 'gbridge/preview_response_too_large');
});

test('/preview/:port and /ports block IOS_NATIVE_RPC_PORT and GRASSBAG_IOS_SUPERVISOR_PORT', async (t) => {
  const rpcServer = createServer((_req, res) => {
    res.writeHead(200, { 'content-type': 'text/plain' });
    res.end('secret-native-rpc');
  });
  const supervisorServer = createServer((_req, res) => {
    res.writeHead(200, { 'content-type': 'text/plain' });
    res.end('secret-supervisor');
  });
  await Promise.all([
    new Promise((r) => rpcServer.listen(0, '127.0.0.1', r)),
    new Promise((r) => supervisorServer.listen(0, '127.0.0.1', r)),
  ]);
  t.after(() => {
    rpcServer.closeAllConnections?.();
    rpcServer.close();
    supervisorServer.closeAllConnections?.();
    supervisorServer.close();
  });

  const rpcPort = rpcServer.address().port;
  const supervisorPort = supervisorServer.address().port;

  const prevRpc = process.env.IOS_NATIVE_RPC_PORT;
  const prevSup = process.env.GRASSBAG_IOS_SUPERVISOR_PORT;
  process.env.IOS_NATIVE_RPC_PORT = String(rpcPort);
  process.env.GRASSBAG_IOS_SUPERVISOR_PORT = String(supervisorPort);
  t.after(() => {
    if (prevRpc === undefined) delete process.env.IOS_NATIVE_RPC_PORT;
    else process.env.IOS_NATIVE_RPC_PORT = prevRpc;
    if (prevSup === undefined) delete process.env.GRASSBAG_IOS_SUPERVISOR_PORT;
    else process.env.GRASSBAG_IOS_SUPERVISOR_PORT = prevSup;
  });

  const { port: bridgePort } = await createBridgeServer(t);

  // Both internal iOS control ports must be blocked with 403 on /preview/:port
  const rpcPreview = await rawReq(bridgePort, `/preview/${rpcPort}/`);
  assert.equal(rpcPreview.status, 403);
  assert.equal(rpcPreview.json?.error?.code, 'gbridge/preview_self_forbidden');

  const supPreview = await rawReq(bridgePort, `/preview/${supervisorPort}/status`);
  assert.equal(supPreview.status, 403);
  assert.equal(supPreview.json?.error?.code, 'gbridge/preview_self_forbidden');

  // Neither internal iOS control port may be advertised by GET /ports
  const portsRes = await rawReq(bridgePort, '/ports');
  assert.equal(portsRes.status, 200);
  const listedPorts = (portsRes.json?.ports ?? []).map((p) => p.port);
  assert.equal(listedPorts.includes(rpcPort), false, 'IOS_NATIVE_RPC_PORT must be excluded from /ports');
  assert.equal(listedPorts.includes(supervisorPort), false, 'GRASSBAG_IOS_SUPERVISOR_PORT must be excluded from /ports');
});
