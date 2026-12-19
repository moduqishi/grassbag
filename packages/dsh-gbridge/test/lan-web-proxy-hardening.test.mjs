import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { createServer as createHttpServer, request as httpRequest } from 'node:http';
import { createServer as createNetServer, connect as netConnect } from 'node:net';
import { Duplex, PassThrough } from 'node:stream';

import {
  buildUpstreamWebHeaders,
  ensureUpstreamDshCookie,
  proxyHttpToLocalWebServer,
  proxyUpgradeToLocalWebServer,
} from '../lib/index.js';

function listenServer(server, host = '127.0.0.1', port = 0) {
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, host, () => {
      server.removeListener('error', reject);
      const addr = server.address();
      resolve(typeof addr === 'object' && addr ? addr.port : 0);
    });
  });
}

function closeServer(server) {
  return new Promise((resolve) => {
    try {
      server.closeAllConnections?.();
    } catch {
      // ignore
    }
    try {
      server.close(() => resolve());
    } catch {
      resolve();
    }
  });
}

function withTimeout(promise, ms, label = 'operation') {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`${label} timed out after ${ms}ms`)), ms);
    timer.unref?.();
    promise.then(
      (v) => {
        clearTimeout(timer);
        resolve(v);
      },
      (err) => {
        clearTimeout(timer);
        reject(err);
      },
    );
  });
}

test('ensureUpstreamDshCookie does not cache fetch failure, timeout, or empty Set-Cookie, and caches valid cookie or explicit no-auth', async () => {
  // 1) Explicit no authenticatedUrl -> allowed to cache empty string.
  const noAuthEntry = { upstreamCookies: new Map() };
  const noAuthCookie = await ensureUpstreamDshCookie(noAuthEntry, { connection: {} }, { port: 12345 });
  assert.equal(noAuthCookie, '');
  assert.equal(noAuthEntry.upstreamCookies.has(12345), true);
  assert.equal(noAuthEntry.upstreamCookies.get(12345)?.cookieHeader, '');

  // 2) Connection refused -> must NOT write negative cache; once server comes up on same port, next call succeeds.
  const probeSrv = createHttpServer((_req, res) => {
    res.writeHead(200);
    res.end('ok');
  });
  const freePort = await listenServer(probeSrv);
  await closeServer(probeSrv);

  const entry = { upstreamCookies: new Map() };
  const ctx = {
    connection: {
      authenticatedUrl: (u) => `${u}?token=secret`,
    },
  };
  const failedCookie = await ensureUpstreamDshCookie(entry, ctx, { port: freePort }, { timeoutMs: 300 });
  assert.equal(failedCookie, '');
  assert.equal(entry.upstreamCookies.has(freePort), false, 'fetch failure must not write negative cache');

  // 3) Timeout -> must NOT write negative cache.
  let mode = 'hang';
  let hits = 0;
  const authServer = createHttpServer((req, res) => {
    hits += 1;
    if (mode === 'hang') {
      // Never respond so timeout triggers.
      return;
    }
    if (mode === 'empty') {
      res.writeHead(200);
      res.end('no cookie');
      return;
    }
    res.writeHead(200, {
      'set-cookie': ['dsh-auth=real-cookie-123; Path=/; HttpOnly', 'other=val; Path=/'],
    });
    res.end('ok');
  });
  const authPort = await listenServer(authServer);
  try {
    const timedOutCookie = await ensureUpstreamDshCookie(entry, ctx, { port: authPort }, { timeoutMs: 80 });
    assert.equal(timedOutCookie, '');
    assert.equal(entry.upstreamCookies.has(authPort), false, 'timeout must not write negative cache');

    // 4) Empty Set-Cookie response -> must NOT write negative cache.
    mode = 'empty';
    const emptyCookie = await ensureUpstreamDshCookie(entry, ctx, { port: authPort }, { timeoutMs: 500 });
    assert.equal(emptyCookie, '');
    assert.equal(entry.upstreamCookies.has(authPort), false, 'empty Set-Cookie must not write negative cache');

    // 5) Healthy non-empty Set-Cookie -> cached and reused without hitting server again.
    mode = 'ok';
    const hitsBeforeOk = hits;
    const validCookie = await ensureUpstreamDshCookie(entry, ctx, { port: authPort }, { timeoutMs: 500 });
    assert.equal(validCookie, 'dsh-auth=real-cookie-123; other=val');
    assert.equal(entry.upstreamCookies.has(authPort), true);
    assert.equal(hits, hitsBeforeOk + 1);

    const cachedCookie = await ensureUpstreamDshCookie(entry, ctx, { port: authPort }, { timeoutMs: 500 });
    assert.equal(cachedCookie, 'dsh-auth=real-cookie-123; other=val');
    assert.equal(hits, hitsBeforeOk + 1, 'valid cookie should be served from cache');

    // 6) forceRefresh failure -> deletes stale cache instead of writing negative cache.
    mode = 'hang';
    const refreshed = await ensureUpstreamDshCookie(entry, ctx, { port: authPort }, { forceRefresh: true, timeoutMs: 80 });
    assert.equal(refreshed, '');
    assert.equal(entry.upstreamCookies.has(authPort), false, 'failed forceRefresh must evict stale entry without negative cache');
  } finally {
    await closeServer(authServer);
  }
});

test('buildUpstreamWebHeaders strips gbridge-lan-auth and dsh-auth cookies case-insensitively', () => {
  const req = {
    headers: {
      host: '192.168.1.10:3081',
      authorization: 'Bearer client-lan-token',
      origin: 'http://192.168.1.10:3081',
      referer: 'http://192.168.1.10:3081/chat?id=1#top',
      cookie: [
        'theme=dark',
        'gbridge-lan-auth-3081=lan1',
        'GBRIDGE-LAN-AUTH=lan2',
        'dsh-auth=forged1',
        'DSH-AUTH=forged2',
        'Dsh-Auth-Session=forged3',
        'my-dsh-auth=allowed',
        'locale=zh-CN',
      ].join('; '),
      'x-custom': 'yes',
    },
  };

  const out = buildUpstreamWebHeaders(req, { port: 4321 }, 'dsh-auth=trusted-upstream');
  assert.equal(out.host, '127.0.0.1:4321');
  assert.equal(out.origin, 'http://127.0.0.1:4321');
  assert.equal(out.referer, 'http://127.0.0.1:4321/chat?id=1#top');
  assert.equal(out.authorization, undefined);
  assert.equal(out['x-custom'], 'yes');
  assert.equal(out.cookie, 'theme=dark; my-dsh-auth=allowed; locale=zh-CN; dsh-auth=trusted-upstream');

  // When only spoofed auth cookies are present and no upstreamCookie exists, cookie header is omitted.
  const outOnlySpoofed = buildUpstreamWebHeaders(
    { headers: { cookie: 'DSH-AUTH=spoof; Gbridge-Lan-Auth=spoof2' } },
    { port: 4321 },
    '',
  );
  assert.equal(outOnlySpoofed.cookie, undefined);
});

test('proxyHttpToLocalWebServer settles promptly on premature client disconnect during streaming response', async () => {
  let upstreamClosed = false;
  let resolveUpstreamClosed;
  const upstreamClosedPromise = new Promise((r) => { resolveUpstreamClosed = r; });

  const upstream = createHttpServer((_req, res) => {
    res.writeHead(200, { 'content-type': 'application/octet-stream' });
    res.write('chunk-1\n');
    res.on('close', () => {
      upstreamClosed = true;
      resolveUpstreamClosed();
    });
    // Intentionally keep stream open to simulate a long-lived response.
  });
  const upstreamPort = await listenServer(upstream);

  let proxyPromise = null;
  const proxyServer = createHttpServer((req, res) => {
    proxyPromise = proxyHttpToLocalWebServer(
      req,
      res,
      { upstreamCookies: new Map() },
      { connection: {} },
      { port: upstreamPort },
      { upstreamTimeoutMs: 5000 },
    );
  });
  const proxyPort = await listenServer(proxyServer);

  try {
    await new Promise((resolve, reject) => {
      const clientReq = httpRequest({ host: '127.0.0.1', port: proxyPort, path: '/stream' }, (clientRes) => {
        clientRes.once('data', (chunk) => {
          assert.equal(chunk.toString('utf8'), 'chunk-1\n');
          // Abruptly disconnect client mid-stream!
          clientReq.destroy();
          resolve();
        });
      });
      clientReq.on('error', () => {
        // Expected after destroy.
      });
      clientReq.end();
      setTimeout(() => reject(new Error('client did not receive first chunk')), 2000).unref?.();
    });

    assert.ok(proxyPromise, 'proxy handler should have been invoked');
    await withTimeout(proxyPromise, 1500, 'proxyHttpToLocalWebServer after client disconnect');
    await withTimeout(upstreamClosedPromise, 1500, 'upstream response close after client disconnect');
    assert.equal(upstreamClosed, true);
  } finally {
    await closeServer(proxyServer);
    await closeServer(upstream);
  }
});

test('proxyHttpToLocalWebServer cleans up upstream request and settles when client req emits aborted/error', async () => {
  let upstreamAborted = false;
  let resolveUpstreamAborted;
  const upstreamAbortedPromise = new Promise((r) => { resolveUpstreamAborted = r; });

  const upstream = createHttpServer((req, _res) => {
    req.on('aborted', () => {
      upstreamAborted = true;
      resolveUpstreamAborted();
    });
    req.on('close', () => {
      if (!req.complete) {
        upstreamAborted = true;
        resolveUpstreamAborted();
      }
    });
    req.resume();
  });
  const upstreamPort = await listenServer(upstream);

  try {
    const fakeReq = new PassThrough();
    fakeReq.method = 'POST';
    fakeReq.url = '/upload';
    fakeReq.headers = { host: '127.0.0.1:3081', 'transfer-encoding': 'chunked' };

    const fakeRes = new PassThrough();
    fakeRes.headersSent = false;
    fakeRes.writeHead = () => {
      fakeRes.headersSent = true;
    };

    const proxyPromise = proxyHttpToLocalWebServer(
      fakeReq,
      fakeRes,
      { upstreamCookies: new Map() },
      { connection: {} },
      { port: upstreamPort },
      { upstreamTimeoutMs: 5000 },
    );

    fakeReq.write('partial-body-chunk');
    await new Promise((r) => setTimeout(r, 40));
    fakeReq.aborted = true;
    fakeReq.emit('aborted');

    await withTimeout(proxyPromise, 1500, 'proxyHttpToLocalWebServer on req aborted');
    await withTimeout(upstreamAbortedPromise, 1500, 'upstream abort on client req aborted');
    assert.equal(upstreamAborted, true);
  } finally {
    await closeServer(upstream);
  }
});

test('proxyHttpToLocalWebServer enforces upstream timeout and returns 502 while exempting SSE streams after headers', async () => {
  const upstream = createHttpServer((req, res) => {
    if (req.url === '/hang') {
      // Never reply to trigger upstreamTimeoutMs.
      return;
    }
    if (req.url === '/sse') {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
      res.write('data: hello\n\n');
      const timer = setTimeout(() => {
        if (!res.writableEnded) {
          res.write('data: after-timeout\n\n');
          res.end();
        }
      }, 180);
      timer.unref?.();
      return;
    }
    res.writeHead(200);
    res.end('ok');
  });
  const upstreamPort = await listenServer(upstream);

  const proxyServer = createHttpServer((req, res) => {
    void proxyHttpToLocalWebServer(
      req,
      res,
      { upstreamCookies: new Map() },
      { connection: {} },
      { port: upstreamPort },
      { upstreamTimeoutMs: 100 },
    );
  });
  const proxyPort = await listenServer(proxyServer);

  try {
    // 1) Hung upstream -> 502 timeout error
    const hangResp = await withTimeout(
      new Promise((resolve, reject) => {
        const req = httpRequest({ host: '127.0.0.1', port: proxyPort, path: '/hang' }, (res) => {
          const chunks = [];
          res.on('data', (c) => chunks.push(c));
          res.on('end', () => resolve({ statusCode: res.statusCode, body: Buffer.concat(chunks).toString('utf8') }));
        });
        req.on('error', reject);
        req.end();
      }),
      1500,
      'hung upstream request',
    );
    assert.equal(hangResp.statusCode, 502);
    assert.match(hangResp.body, /gbridge\/upstream_web_unreachable/);

    // 2) SSE stream stays alive longer than upstreamTimeoutMs (100ms) and delivers second event at 180ms
    const sseResp = await withTimeout(
      new Promise((resolve, reject) => {
        const req = httpRequest({ host: '127.0.0.1', port: proxyPort, path: '/sse' }, (res) => {
          const chunks = [];
          res.on('data', (c) => chunks.push(c));
          res.on('end', () => resolve({ statusCode: res.statusCode, body: Buffer.concat(chunks).toString('utf8') }));
        });
        req.on('error', reject);
        req.end();
      }),
      1500,
      'SSE stream past upstreamTimeoutMs',
    );
    assert.equal(sseResp.statusCode, 200);
    assert.match(sseResp.body, /data: hello/);
    assert.match(sseResp.body, /data: after-timeout/);
  } finally {
    await closeServer(proxyServer);
    await closeServer(upstream);
  }
});

test('proxyUpgradeToLocalWebServer rejects with 502 before connect, times out hanging connect, and never writes HTTP 502 into active upgraded stream', async () => {
  // 1) Pre-connect failure (unreachable port) -> writes HTTP/1.1 502 Bad Gateway.
  const tmpSrv = createNetServer();
  const closedPort = await listenServer(tmpSrv);
  await closeServer(tmpSrv);

  const preErrEntry = { upstreamCookies: new Map(), proxiedSockets: new Set() };
  const preErrClient = new PassThrough();
  const preErrChunks = [];
  preErrClient.on('data', (c) => preErrChunks.push(c));
  const preErrEnded = new Promise((r) => {
    preErrClient.once('finish', r);
    preErrClient.once('close', r);
  });

  await proxyUpgradeToLocalWebServer(
    { method: 'GET', url: '/ws', httpVersion: '1.1', headers: { host: '127.0.0.1:3081', upgrade: 'websocket' } },
    preErrClient,
    Buffer.alloc(0),
    preErrEntry,
    { connection: {} },
    { port: closedPort },
    { connectTimeoutMs: 500 },
  );
  await withTimeout(preErrEnded, 1500, 'pre-connect error 502');
  assert.match(Buffer.concat(preErrChunks).toString('utf8'), /^HTTP\/1\.1 502 Bad Gateway\r\n/);
  assert.equal(preErrEntry.proxiedSockets.size, 0);

  // 2) Hanging netConnect -> connectTimeoutMs fires 502 and destroys hanging upstream socket.
  const hangEntry = { upstreamCookies: new Map(), proxiedSockets: new Set() };
  const hangClient = new PassThrough();
  const hangChunks = [];
  hangClient.on('data', (c) => hangChunks.push(c));
  const hangEnded = new Promise((r) => {
    hangClient.once('finish', r);
    hangClient.once('close', r);
  });
  let fakeUpstreamDestroyed = false;
  const fakeHangingConnect = () => {
    const sock = new EventEmitter();
    sock.destroyed = false;
    sock.destroy = () => {
      if (!sock.destroyed) {
        sock.destroyed = true;
        fakeUpstreamDestroyed = true;
        sock.emit('close');
      }
    };
    return sock;
  };

  await proxyUpgradeToLocalWebServer(
    { method: 'GET', url: '/ws', httpVersion: '1.1', headers: { host: '127.0.0.1:3081', upgrade: 'websocket' } },
    hangClient,
    Buffer.alloc(0),
    hangEntry,
    { connection: {} },
    { port: 54321 },
    { connectTimeoutMs: 80, connectImpl: fakeHangingConnect },
  );
  await withTimeout(hangEnded, 1500, 'connect timeout 502');
  assert.match(Buffer.concat(hangChunks).toString('utf8'), /^HTTP\/1\.1 502 Bad Gateway\r\n/);
  assert.equal(fakeUpstreamDestroyed, true);
  assert.equal(hangEntry.proxiedSockets.size, 0);

  // 3) Post-connect (upgraded) upstream error -> MUST NOT write HTTP/1.1 502 plaintext into binary stream,
  //    and connect timer must be cleared on connect so active stream survives past connectTimeoutMs.
  const upgradedEntry = { upstreamCookies: new Map(), proxiedSockets: new Set() };
  const clientReceived = [];
  const clientSocket = new Duplex({
    read() {},
    write(chunk, _enc, cb) {
      clientReceived.push(Buffer.from(chunk));
      cb();
    },
  });
  const clientClosed = new Promise((r) => clientSocket.once('close', r));

  const upstreamReceived = [];
  const fakeUpstream = new Duplex({
    read() {},
    write(chunk, _enc, cb) {
      upstreamReceived.push(Buffer.from(chunk));
      cb();
    },
  });
  const connectImpl = () => {
    queueMicrotask(() => {
      fakeUpstream.emit('connect');
    });
    return fakeUpstream;
  };

  await proxyUpgradeToLocalWebServer(
    { method: 'GET', url: '/ws', httpVersion: '1.1', headers: { host: '127.0.0.1:3081', upgrade: 'websocket' } },
    clientSocket,
    Buffer.from([0x81, 0x02, 0x68, 0x69]),
    upgradedEntry,
    { connection: {} },
    { port: 54321 },
    { connectTimeoutMs: 60, connectImpl },
  );

  // Wait longer than connectTimeoutMs (60ms) to verify timer was cleared on connect.
  await new Promise((r) => setTimeout(r, 110));
  assert.equal(clientSocket.destroyed, false, 'connect timer must be cleared after connect');
  assert.match(Buffer.concat(upstreamReceived).toString('utf8'), /^GET \/ws HTTP\/1\.1\r\n/);

  // Push binary WS frame from upstream to client, then trigger upstream socket error mid-stream.
  const binaryFrame = Buffer.from([0x82, 0x04, 0xde, 0xad, 0xbe, 0xef]);
  fakeUpstream.push(binaryFrame);
  await new Promise((r) => setTimeout(r, 20));
  fakeUpstream.emit('error', new Error('ECONNRESET'));

  await withTimeout(clientClosed, 1500, 'client socket destroy after post-upgrade upstream error');
  const receivedBuf = Buffer.concat(clientReceived);
  assert.equal(receivedBuf.toString('utf8').includes('HTTP/1.1 502'), false, 'must never write HTTP 502 plaintext into upgraded binary stream');
  assert.equal(receivedBuf.includes(binaryFrame), true);
  assert.equal(clientSocket.destroyed, true);
  assert.equal(fakeUpstream.destroyed, true);
  assert.equal(upgradedEntry.proxiedSockets.size, 0);
});
