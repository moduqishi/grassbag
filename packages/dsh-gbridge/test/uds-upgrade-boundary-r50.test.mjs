import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { createServer as createHttpServer, request as httpRequest } from 'node:http';
import { connect as netConnect } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { PREFIX, STREAM_PATH, apply } from '../lib/index.js';
import { resolveLocalWebServerInfo } from '../lib/domains/meta.js';
import { lanCookieNameForPort, signLanCookieValue } from '../lib/http-util.js';

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const LISTENER_REGISTRY_SYM = Symbol.for('grassbag.gbridge.listenerRegistry');

function listenHttpServer(server, host = '127.0.0.1', port = 0) {
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, host, () => {
      server.removeListener('error', reject);
      const addr = server.address();
      resolve(typeof addr === 'object' && addr ? addr.port : 0);
    });
  });
}

function closeServer(server, sockets = null) {
  return new Promise((resolve) => {
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      resolve();
    };
    const guard = setTimeout(finish, 800);
    guard.unref?.();
    if (sockets) {
      for (const sock of sockets) {
        try { sock.destroy(); } catch { /* ignore */ }
      }
      sockets.clear();
    }
    try {
      server.closeAllConnections?.();
    } catch {
      // ignore
    }
    try {
      server.close(() => {
        clearTimeout(guard);
        finish();
      });
    } catch {
      clearTimeout(guard);
      finish();
    }
  });
}

async function waitForUdsReady(socketPath, timeoutMs = 3000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(socketPath)) {
      const reachable = await new Promise((resolve) => {
        const probe = netConnect(socketPath);
        probe.once('connect', () => {
          probe.destroy();
          resolve(true);
        });
        probe.once('error', () => {
          probe.destroy();
          resolve(false);
        });
      });
      if (reachable) return;
    }
    await new Promise((r) => setTimeout(r, 20));
  }
  throw new Error(`UDS listener did not become ready at ${socketPath}`);
}

function encodeClientTextFrame(text) {
  const payload = Buffer.from(text, 'utf8');
  const mask = randomBytes(4);
  const masked = Buffer.alloc(payload.length);
  for (let i = 0; i < payload.length; i++) masked[i] = payload[i] ^ mask[i & 3];
  const header = payload.length < 126
    ? Buffer.from([0x81, 0x80 | payload.length])
    : Buffer.from([0x81, 0x80 | 126, (payload.length >> 8) & 0xff, payload.length & 0xff]);
  return Buffer.concat([header, mask, masked]);
}

function decodeFirstServerTextFrame(buf) {
  if (buf.length < 2) return null;
  const opcode = buf[0] & 0x0f;
  let len = buf[1] & 0x7f;
  let offset = 2;
  if (len === 126) {
    if (buf.length < 4) return null;
    len = buf.readUInt16BE(2);
    offset = 4;
  } else if (len === 127) {
    if (buf.length < 10) return null;
    len = Number(buf.readBigUInt64BE(2));
    offset = 10;
  }
  if (buf.length < offset + len) return null;
  if (opcode !== 0x01) return null;
  return buf.subarray(offset, offset + len).toString('utf8');
}

function encodeClientCloseFrame() {
  const mask = randomBytes(4);
  return Buffer.concat([Buffer.from([0x88, 0x80]), mask]);
}

function rawUdsUpgrade(socketPath, path, extraHeaders = {}, { sendHello = false } = {}) {
  const wsKey = randomBytes(16).toString('base64');
  const expectedAccept = createHash('sha1').update(`${wsKey}${WS_GUID}`).digest('base64');
  const headers = {
    Host: '127.0.0.1:3081',
    Upgrade: 'websocket',
    Connection: 'Upgrade',
    'Sec-WebSocket-Key': wsKey,
    'Sec-WebSocket-Version': '13',
    ...extraHeaders,
  };
  return new Promise((resolve, reject) => {
    const sock = netConnect(socketPath);
    let rawBuf = Buffer.alloc(0);
    let headerEnd = -1;
    let settled = false;
    let helloSent = false;

    const timer = setTimeout(() => {
      finish(new Error(`Timed out waiting for UDS upgrade response on ${path}`));
    }, 3000);
    timer.unref?.();

    const finish = (err, result) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (result?.statusLine?.startsWith('HTTP/1.1 101 ') && !sock.destroyed && sock.writable) {
        try { sock.write(encodeClientCloseFrame()); } catch { /* ignore */ }
      }
      try { sock.destroy(); } catch { /* ignore */ }
      if (err) reject(err);
      else resolve(result);
    };

    sock.on('error', (err) => {
      if (headerEnd !== -1) {
        const headStr = rawBuf.subarray(0, headerEnd).toString('utf8');
        finish(null, { statusLine: headStr.split('\r\n')[0], headersText: headStr, expectedAccept, welcome: null });
        return;
      }
      finish(err);
    });

    sock.on('data', (chunk) => {
      rawBuf = Buffer.concat([rawBuf, chunk]);
      if (headerEnd === -1) {
        headerEnd = rawBuf.indexOf('\r\n\r\n');
        if (headerEnd === -1) return;
      }
      const headStr = rawBuf.subarray(0, headerEnd).toString('utf8');
      const statusLine = headStr.split('\r\n')[0];
      const is101 = statusLine.startsWith('HTTP/1.1 101 ');
      if (!is101 || !sendHello) {
        finish(null, { statusLine, headersText: headStr, expectedAccept, welcome: null });
        return;
      }
      if (!helloSent) {
        helloSent = true;
        sock.write(encodeClientTextFrame(JSON.stringify({ op: 'hello', v: 1, clientId: 'uds-r50-test' })));
      }
      const body = rawBuf.subarray(headerEnd + 4);
      const frame = decodeFirstServerTextFrame(body);
      if (frame) {
        finish(null, { statusLine, headersText: headStr, expectedAccept, welcome: JSON.parse(frame) });
      }
    });

    sock.on('end', () => {
      if (headerEnd !== -1) {
        const headStr = rawBuf.subarray(0, headerEnd).toString('utf8');
        finish(null, { statusLine: headStr.split('\r\n')[0], headersText: headStr, expectedAccept, welcome: null });
      } else {
        finish(new Error(`Socket ended before HTTP response headers on ${path}`));
      }
    });

    sock.once('connect', () => {
      const lines = [`GET ${path} HTTP/1.1`];
      for (const [k, v] of Object.entries(headers)) {
        if (v !== undefined) lines.push(`${k}: ${v}`);
      }
      lines.push('', '');
      sock.write(lines.join('\r\n'));
    });
  });
}

function udsHttpRequest(socketPath, path, headers = {}) {
  return new Promise((resolve, reject) => {
    const req = httpRequest(
      { socketPath, path, method: 'GET', agent: false, headers: { connection: 'close', ...headers } },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          resolve({
            statusCode: res.statusCode,
            headers: res.headers,
            body: Buffer.concat(chunks).toString('utf8'),
          });
        });
      },
    );
    req.on('error', reject);
    req.end();
  });
}

async function createUdsTestFixture(t) {
  let upstreamTcpConnections = 0;
  let upstreamHttpRequests = 0;
  let upstreamUpgradeAttempts = 0;
  let authenticatedUrlCalls = 0;

  const upstreamSockets = new Set();
  const udsServerSockets = new Set();

  const upstream = createHttpServer((req, res) => {
    upstreamHttpRequests += 1;
    res.writeHead(200, {
      'content-type': 'text/plain',
      'set-cookie': 'dsh-auth=upstream-secret-cookie; Path=/; HttpOnly',
    });
    res.end('upstream-ok');
  });
  upstream.on('connection', (sock) => {
    upstreamTcpConnections += 1;
    upstreamSockets.add(sock);
    sock.once('close', () => upstreamSockets.delete(sock));
  });
  upstream.on('upgrade', (req, socket) => {
    upstreamUpgradeAttempts += 1;
    const key = req.headers['sec-websocket-key'] || '';
    const accept = createHash('sha1').update(`${key}${WS_GUID}`).digest('base64');
    socket.write(
      'HTTP/1.1 101 Switching Protocols\r\n' +
      'Upgrade: websocket\r\n' +
      'Connection: Upgrade\r\n' +
      `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
    );
    socket.end();
  });
  const upstreamPort = await listenHttpServer(upstream);

  const dir = mkdtempSync(join(tmpdir(), 'gb-uds-r50-'));
  const socketPath = join(dir, 'b.sock');
  const udsToken = `uds-r50-secret-${randomBytes(12).toString('hex')}`;
  const ownerAbort = new AbortController();
  const ownerPeer = { id: 'owner-uds-r50', principal: { kind: 'owner' }, signal: ownerAbort.signal };

  const services = {
    webServer: {
      host: '127.0.0.1',
      port: upstreamPort,
      getOrigin: () => `http://127.0.0.1:${upstreamPort}`,
    },
    clientModules: { release: { version: '0.3.99' } },
    connection: {
      operator: ownerPeer,
      authenticatedUrl: (targetUrl) => {
        authenticatedUrlCalls += 1;
        return `${targetUrl}?bootstrap=1`;
      },
      admit: () => ({ peer: ownerPeer }),
    },
    typertGateway: {
      listEndpoints: () => [],
      call: async () => ({}),
    },
  };

  const effects = [];
  const fakeCtx = {
    logger: { info() {}, warn() {}, error() {}, debug() {} },
    get: (name) => services[name],
    provide: () => {},
    effect: (fn) => {
      const d = fn();
      if (typeof d === 'function') effects.push(d);
    },
    inject: () => {},
  };

  const wsInfo = resolveLocalWebServerInfo(fakeCtx);
  assert.equal(wsInfo.canProxyOnLan, true, 'fixture must simulate a proxyable local webServer');
  assert.equal(wsInfo.port, upstreamPort);

  apply(fakeCtx, { unixSocket: socketPath, unixToken: udsToken, isLocalAndroid: true });
  await waitForUdsReady(socketPath);

  const initialEntry = globalThis[LISTENER_REGISTRY_SYM]?.activeUdsListeners?.get(socketPath);
  if (initialEntry?.server) {
    initialEntry.server.on('connection', (sock) => {
      udsServerSockets.add(sock);
      sock.once('close', () => udsServerSockets.delete(sock));
    });
  }

  t.after(async () => {
    for (const d of effects.reverse()) {
      try { d(); } catch { /* ignore */ }
    }
    const registry = globalThis[LISTENER_REGISTRY_SYM];
    const entry = registry?.activeUdsListeners?.get(socketPath);
    if (entry) {
      if (entry.closeTimer) {
        clearTimeout(entry.closeTimer);
        entry.closeTimer = null;
      }
      if (entry.readyPoller) {
        clearInterval(entry.readyPoller);
        entry.readyPoller = null;
      }
      if (entry.retryTimer) {
        clearTimeout(entry.retryTimer);
        entry.retryTimer = null;
      }
      registry.activeUdsListeners.delete(socketPath);
      if (entry.server) {
        await closeServer(entry.server, udsServerSockets);
      }
    }
    await closeServer(upstream, upstreamSockets);
    rmSync(dir, { recursive: true, force: true });
  });

  return {
    socketPath,
    udsToken,
    upstreamPort,
    getUpstreamStats: () => ({
      upstreamTcpConnections,
      upstreamHttpRequests,
      upstreamUpgradeAttempts,
      authenticatedUrlCalls,
    }),
  };
}

test('UDS upgrade strictly rejects non-/stream paths with 404 without proxying or leaking LAN state even when canProxyOnLan is true', async (t) => {
  const { socketPath, udsToken, getUpstreamStats } = await createUdsTestFixture(t);

  const unscopedLanCookie = `gbridge-lan-auth=${signLanCookieValue(udsToken)}`;
  const scopedLanCookie = `${lanCookieNameForPort(3081)}=${signLanCookieValue(udsToken)}`;

  const authVariants = [
    { label: 'valid Bearer token', headers: { Authorization: `Bearer ${udsToken}`, Origin: 'http://127.0.0.1:3081' } },
    { label: 'unscoped gbridge-lan-auth cookie', headers: { Cookie: unscopedLanCookie, Origin: 'http://127.0.0.1:3081' } },
    { label: 'port-scoped gbridge-lan-auth cookie', headers: { Cookie: scopedLanCookie, Origin: 'http://127.0.0.1:3081' } },
    { label: 'no credentials', headers: { Origin: 'http://127.0.0.1:3081' } },
  ];

  const nonStreamPaths = [
    '/ws',
    '/api/ws',
    '/',
    '/plugins/events',
    `${PREFIX}/other`,
    `${STREAM_PATH}/extra`,
    `/ws?token=${encodeURIComponent(udsToken)}`,
  ];

  for (const path of nonStreamPaths) {
    for (const variant of authVariants) {
      const res = await rawUdsUpgrade(socketPath, path, variant.headers);
      assert.equal(
        res.statusLine,
        'HTTP/1.1 404 Not Found',
        `UDS upgrade on ${path} (${variant.label}) must return 404 Not Found, got: ${res.statusLine}`,
      );
    }
  }

  // Upstream local WebServer must NEVER have been contacted.
  assert.deepEqual(getUpstreamStats(), {
    upstreamTcpConnections: 0,
    upstreamHttpRequests: 0,
    upstreamUpgradeAttempts: 0,
    authenticatedUrlCalls: 0,
  });

  // UDS listener entry must remain free of LAN proxy fields (`boundPort`, `upstreamCookies`, `proxiedSockets`).
  const entry = globalThis[LISTENER_REGISTRY_SYM]?.activeUdsListeners?.get(socketPath);
  assert.ok(entry, 'UDS listener entry should be registered');
  assert.equal(entry.boundPort, undefined);
  assert.equal(entry.upstreamCookies, undefined);
  assert.equal(entry.proxiedSockets, undefined);
});

test('UDS /stream upgrade enforces UDS Bearer auth and rejects LAN cookies, wrong tokens, and missing tokens with 401', async (t) => {
  const { socketPath, udsToken, getUpstreamStats } = await createUdsTestFixture(t);

  const unscopedLanCookie = `gbridge-lan-auth=${signLanCookieValue(udsToken)}`;
  const scopedLanCookie = `${lanCookieNameForPort(3081)}=${signLanCookieValue(udsToken)}`;

  // 1) Valid Bearer token -> 101 Switching Protocols + hello/welcome handshake
  const bearerRes = await rawUdsUpgrade(
    socketPath,
    STREAM_PATH,
    { Authorization: `Bearer ${udsToken}` },
    { sendHello: true },
  );
  assert.equal(bearerRes.statusLine, 'HTTP/1.1 101 Switching Protocols');
  assert.ok(bearerRes.headersText.includes(`Sec-WebSocket-Accept: ${bearerRes.expectedAccept}`));
  assert.equal(bearerRes.welcome?.op, 'welcome');

  // 2) Valid query token on /stream -> 101 Switching Protocols
  const queryRes = await rawUdsUpgrade(
    socketPath,
    `${STREAM_PATH}?token=${encodeURIComponent(udsToken)}`,
    {},
    { sendHello: true },
  );
  assert.equal(queryRes.statusLine, 'HTTP/1.1 101 Switching Protocols');
  assert.equal(queryRes.welcome?.op, 'welcome');

  // 3) LAN cookies alone, wrong token, or missing token -> 401 Unauthorized
  const rejectedCases = [
    { label: 'unscoped gbridge-lan-auth cookie only', headers: { Cookie: unscopedLanCookie, Origin: 'http://127.0.0.1:3081' } },
    { label: 'port-scoped gbridge-lan-auth cookie only', headers: { Cookie: scopedLanCookie, Origin: 'http://127.0.0.1:3081' } },
    { label: 'wrong Bearer token', headers: { Authorization: 'Bearer wrong-uds-token' } },
    { label: 'missing auth credentials', headers: {} },
  ];

  for (const tc of rejectedCases) {
    const res = await rawUdsUpgrade(socketPath, STREAM_PATH, tc.headers);
    assert.equal(
      res.statusLine,
      'HTTP/1.1 401 Unauthorized',
      `UDS /stream upgrade with ${tc.label} must return 401 Unauthorized, got: ${res.statusLine}`,
    );
  }

  // Also verify UDS HTTP path rejects LAN cookie and never proxies non-bridge paths to local WebServer.
  const httpCookieRes = await udsHttpRequest(socketPath, `${PREFIX}/capabilities`, {
    Host: '127.0.0.1:3081',
    Cookie: unscopedLanCookie,
  });
  assert.equal(httpCookieRes.statusCode, 401);

  const httpUnknownRes = await udsHttpRequest(socketPath, '/index.html', {
    Host: '127.0.0.1:3081',
    Authorization: `Bearer ${udsToken}`,
  });
  assert.equal(httpUnknownRes.statusCode, 404);

  assert.deepEqual(getUpstreamStats(), {
    upstreamTcpConnections: 0,
    upstreamHttpRequests: 0,
    upstreamUpgradeAttempts: 0,
    authenticatedUrlCalls: 0,
  });
});
