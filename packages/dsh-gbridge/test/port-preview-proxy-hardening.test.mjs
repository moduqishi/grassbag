import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer, request as httpRequest } from 'node:http';
import { createServer as createNetServer } from 'node:net';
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

function closeHttpServer(server) {
  server.closeAllConnections?.();
  if (!server.listening) return Promise.resolve();
  return new Promise((resolve) => server.close(() => resolve()));
}

function createTrackedNetServer(t, onSocket) {
  const sockets = new Set();
  const timers = new Set();
  const server = createNetServer((socket) => {
    sockets.add(socket);
    socket.on('error', () => {});
    socket.once('close', () => sockets.delete(socket));
    onSocket(socket, timers);
  });
  t.after(async () => {
    for (const timer of timers) clearTimeout(timer);
    timers.clear();
    for (const socket of sockets) {
      try { socket.destroy(); } catch {}
    }
    sockets.clear();
    if (server.listening) {
      await new Promise((resolve) => server.close(() => resolve()));
    }
  });
  return server;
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
  const core = createGbridgeCore(ctx, { bootId: 'boot-port-preview-hardening-test' });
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

test('port preview proxy rejects control characters in decoded targetPath with 400 validation_error', async (t) => {
  let upstreamHits = 0;
  const upstream = createServer((_req, res) => {
    upstreamHits += 1;
    res.writeHead(200, { 'content-type': 'text/plain' });
    res.end('should-not-reach');
  });
  await new Promise((r) => upstream.listen(0, '127.0.0.1', r));
  t.after(() => closeHttpServer(upstream));
  const upstreamPort = upstream.address().port;
  const { port: bridgePort } = await createBridgeServer(t);

  for (const badPath of [
    `/preview/${upstreamPort}/foo%0d%0aX-Injected:%201`,
    `/preview/${upstreamPort}/foo%0aBar`,
    `/preview/${upstreamPort}/foo%00bar`,
    `/preview/${upstreamPort}/foo%1fbar`,
    `/preview/${upstreamPort}/foo%7fbar`,
  ]) {
    const res = await rawReq(bridgePort, badPath);
    assert.equal(res.status, 400, `expected 400 for ${badPath}`);
    assert.equal(res.json?.error?.code, 'gbridge/validation_error', `expected validation_error for ${badPath}`);
  }
  assert.equal(upstreamHits, 0, 'upstream must not be contacted for paths containing control characters');
});

test('port preview proxy sanitizes control characters in forwarded content-type and location headers', async (t) => {
  const upstream = createTrackedNetServer(t, (socket) => {
    let reqBuf = '';
    socket.on('data', (chunk) => {
      reqBuf += chunk.toString('latin1');
      if (!reqBuf.includes('\r\n\r\n')) return;
      const firstLine = reqBuf.split('\r\n')[0] || '';
      const reqPath = firstLine.split(' ')[1] || '/';
      if (reqPath === '/tab-headers') {
        socket.end(
          'HTTP/1.1 302 Found\r\n' +
          'Content-Type: text/plain\t; charset=utf-8\r\n' +
          'Location: /next\tstep\r\n' +
          'Content-Length: 2\r\n' +
          '\r\n' +
          'ok',
        );
        return;
      }
      if (reqPath === '/blank-control-headers') {
        socket.end(
          'HTTP/1.1 302 Found\r\n' +
          'Content-Type: \t\t\r\n' +
          'Location: \t\r\n' +
          'Content-Length: 2\r\n' +
          '\r\n' +
          'ok',
        );
        return;
      }
      socket.end('HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n');
    });
  });
  await new Promise((r) => upstream.listen(0, '127.0.0.1', r));
  const upstreamPort = upstream.address().port;
  const { port: bridgePort } = await createBridgeServer(t);

  const tabRes = await rawReq(bridgePort, `/preview/${upstreamPort}/tab-headers`);
  assert.equal(tabRes.status, 302);
  assert.equal(tabRes.headers['content-type'], 'text/plain; charset=utf-8');
  assert.equal(tabRes.headers['x-gbridge-upstream-location'], '/nextstep');
  assert.equal(/[\x00-\x1f\x7f]/.test(tabRes.headers['content-type']), false);
  assert.equal(/[\x00-\x1f\x7f]/.test(tabRes.headers['x-gbridge-upstream-location']), false);

  const blankRes = await rawReq(bridgePort, `/preview/${upstreamPort}/blank-control-headers`);
  assert.equal(blankRes.status, 302);
  assert.equal(blankRes.headers['content-type'], 'application/octet-stream');
  assert.equal(blankRes.headers['x-gbridge-upstream-location'], undefined);
});

test('port preview proxy enforces total wall-clock timeout on slow trickling streams with 504 preview_timeout', async (t) => {
  const prevTimeout = process.env.GBRIDGE_PREVIEW_TOTAL_TIMEOUT_MS;
  process.env.GBRIDGE_PREVIEW_TOTAL_TIMEOUT_MS = '150';
  t.after(() => {
    if (prevTimeout === undefined) delete process.env.GBRIDGE_PREVIEW_TOTAL_TIMEOUT_MS;
    else process.env.GBRIDGE_PREVIEW_TOTAL_TIMEOUT_MS = prevTimeout;
  });

  const timers = new Set();
  const upstream = createServer((req, res) => {
    req.on('error', () => {});
    res.on('error', () => {});
    res.writeHead(200, { 'content-type': 'text/plain' });
    res.write('start');
    const interval = setInterval(() => {
      if (res.destroyed || res.writableEnded) {
        clearInterval(interval);
        timers.delete(interval);
        return;
      }
      res.write('x');
    }, 30);
    timers.add(interval);
    res.on('close', () => {
      clearInterval(interval);
      timers.delete(interval);
    });
  });
  await new Promise((r) => upstream.listen(0, '127.0.0.1', r));
  t.after(async () => {
    for (const timer of timers) clearInterval(timer);
    timers.clear();
    await closeHttpServer(upstream);
  });
  const upstreamPort = upstream.address().port;
  const { port: bridgePort } = await createBridgeServer(t);

  const startedAt = Date.now();
  const res = await rawReq(bridgePort, `/preview/${upstreamPort}/slow-stream`);
  const elapsedMs = Date.now() - startedAt;

  assert.equal(res.status, 504);
  assert.equal(res.json?.error?.code, 'gbridge/preview_timeout');
  assert.ok(elapsedMs < 3000, `expected fast wall-clock timeout, got ${elapsedMs}ms`);
});

test('port preview proxy rejects truncated fixed-length and chunked upstream streams with 502 preview_upstream_aborted', async (t) => {
  const upstream = createTrackedNetServer(t, (socket, timers) => {
    let reqBuf = '';
    socket.on('data', (chunk) => {
      reqBuf += chunk.toString('latin1');
      if (!reqBuf.includes('\r\n\r\n')) return;
      const firstLine = reqBuf.split('\r\n')[0] || '';
      const reqPath = firstLine.split(' ')[1] || '/';
      if (reqPath === '/truncated-fixed') {
        socket.write('HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 1000\r\n\r\npartial');
        const timer = setTimeout(() => {
          timers.delete(timer);
          if (!socket.destroyed) socket.destroy();
        }, 10);
        timers.add(timer);
        return;
      }
      if (reqPath === '/truncated-chunked') {
        socket.write('HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n');
        const timer = setTimeout(() => {
          timers.delete(timer);
          if (!socket.destroyed) socket.end();
        }, 10);
        timers.add(timer);
        return;
      }
      socket.end('HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n');
    });
  });
  await new Promise((r) => upstream.listen(0, '127.0.0.1', r));
  const upstreamPort = upstream.address().port;
  const { port: bridgePort } = await createBridgeServer(t);

  const fixedRes = await rawReq(bridgePort, `/preview/${upstreamPort}/truncated-fixed`);
  assert.equal(fixedRes.status, 502);
  assert.equal(fixedRes.json?.error?.code, 'gbridge/preview_upstream_aborted');

  const chunkedRes = await rawReq(bridgePort, `/preview/${upstreamPort}/truncated-chunked`);
  assert.equal(chunkedRes.status, 502);
  assert.equal(chunkedRes.json?.error?.code, 'gbridge/preview_upstream_aborted');
});

test('port preview proxy preserves GbridgeError (413 / 504 / 502 aborted) on IPv6 ::1 fallback', async (t) => {
  const prevTimeout = process.env.GBRIDGE_PREVIEW_TOTAL_TIMEOUT_MS;
  process.env.GBRIDGE_PREVIEW_TOTAL_TIMEOUT_MS = '150';
  t.after(() => {
    if (prevTimeout === undefined) delete process.env.GBRIDGE_PREVIEW_TOTAL_TIMEOUT_MS;
    else process.env.GBRIDGE_PREVIEW_TOTAL_TIMEOUT_MS = prevTimeout;
  });

  const v6Upstream = createTrackedNetServer(t, (socket, timers) => {
    let reqBuf = '';
    socket.on('data', (chunk) => {
      reqBuf += chunk.toString('latin1');
      if (!reqBuf.includes('\r\n\r\n')) return;
      const firstLine = reqBuf.split('\r\n')[0] || '';
      const reqPath = firstLine.split(' ')[1] || '/';
      if (reqPath === '/ok') {
        socket.end('HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nv6-ok');
        return;
      }
      if (reqPath === '/huge') {
        socket.end(
          `HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: ${25 * 1024 * 1024}\r\n\r\n`,
        );
        return;
      }
      if (reqPath === '/slow') {
        socket.write('HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n');
        const interval = setInterval(() => {
          if (socket.destroyed) {
            clearInterval(interval);
            timers.delete(interval);
            return;
          }
          socket.write('1\r\nb\r\n');
        }, 30);
        timers.add(interval);
        socket.on('close', () => {
          clearInterval(interval);
          timers.delete(interval);
        });
        return;
      }
      if (reqPath === '/aborted') {
        socket.write('HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 500\r\n\r\nhalf');
        const timer = setTimeout(() => {
          timers.delete(timer);
          if (!socket.destroyed) socket.destroy();
        }, 10);
        timers.add(timer);
        return;
      }
      socket.end('HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n');
    });
  });

  try {
    await new Promise((resolve, reject) => {
      v6Upstream.once('error', reject);
      v6Upstream.listen({ host: '::1', port: 0, ipv6Only: true }, () => {
        v6Upstream.removeListener('error', reject);
        resolve();
      });
    });
  } catch (err) {
    if (err?.code === 'EAFNOSUPPORT' || err?.code === 'EADDRNOTAVAIL') {
      t.skip('IPv6 loopback ::1 is not available in this environment');
      return;
    }
    throw err;
  }

  const v6Port = v6Upstream.address().port;
  const { port: bridgePort } = await createBridgeServer(t);

  const okRes = await rawReq(bridgePort, `/preview/${v6Port}/ok`);
  assert.equal(okRes.status, 200);
  assert.equal(okRes.body.toString('utf8'), 'v6-ok');

  const hugeRes = await rawReq(bridgePort, `/preview/${v6Port}/huge`);
  assert.equal(hugeRes.status, 413);
  assert.equal(hugeRes.json?.error?.code, 'gbridge/preview_response_too_large');

  const slowRes = await rawReq(bridgePort, `/preview/${v6Port}/slow`);
  assert.equal(slowRes.status, 504);
  assert.equal(slowRes.json?.error?.code, 'gbridge/preview_timeout');

  const abortedRes = await rawReq(bridgePort, `/preview/${v6Port}/aborted`);
  assert.equal(abortedRes.status, 502);
  assert.equal(abortedRes.json?.error?.code, 'gbridge/preview_upstream_aborted');
});
