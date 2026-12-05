import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { createServer, request as httpRequest } from 'node:http';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

import {
  createGbridgeCore,
  PREFIX,
  startLanBridgeListener,
} from '../lib/index.js';
import { GatewayAdapter } from '../lib/gateway.js';
import { StreamHub } from '../lib/stream-hub.js';
import { mountPhoneTools } from '../lib/phone-tools.js';

function rawReq(port, path, { method = 'GET', headers = {} } = {}) {
  return new Promise((resolve, reject) => {
    const req = httpRequest(
      {
        host: '127.0.0.1',
        port,
        path,
        method,
        headers,
      },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          resolve({
            status: res.statusCode,
            headers: res.headers,
            text,
            json: text ? JSON.parse(text) : null,
          });
        });
      },
    );
    req.on('error', reject);
    req.end();
  });
}

function createFakeWs({ writableLength = 0 } = {}) {
  const emitter = new EventEmitter();
  const sent = [];
  const closeCalls = [];
  let terminated = false;
  emitter.closed = false;
  emitter.socket = { writableLength };
  emitter.sendJson = (obj) => {
    sent.push(obj);
  };
  emitter.sendText = (raw) => {
    sent.push(JSON.parse(raw));
  };
  emitter.ping = () => {};
  emitter.close = (code, reason) => {
    closeCalls.push({ code, reason });
    emitter.closed = true;
    emitter.emit('close', code, reason);
  };
  emitter.terminate = () => {
    terminated = true;
    emitter.closed = true;
    emitter.emit('close', 1006, 'terminated');
  };
  return {
    ws: emitter,
    sent,
    closeCalls,
    get terminated() {
      return terminated;
    },
  };
}

test('GET /gbridge/v1/healthz returns O(1) readiness payload and 503 with Retry-After once disposed', async (t) => {
  const ctx = {
    get: (k) => ({
      typertGateway: {
        claimsEndpoint: () => true,
        collectSrcClaims: () => [],
        operatorPeer: () => ({ id: 'op' }),
      },
      connection: { admit: () => ({ peer: { id: 'op' } }) },
      webServer: { host: '127.0.0.1', port: 3080 },
    })[k],
    logger: { warn: () => {} },
  };
  const core = createGbridgeCore(ctx, { bootId: 'boot-healthz-1' });
  const server = createServer((req, res) => core.handleHttp(req, res, { mode: 'webServer' }));
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const { port } = server.address();
  t.after(() => {
    core.dispose();
    server.closeAllConnections?.();
    server.close();
  });

  const okRes = await rawReq(port, `${PREFIX}/healthz`, {
    headers: { cookie: 'dsh-auth=ok' },
  });
  assert.equal(okRes.status, 200);
  assert.equal(okRes.json.ok, true);
  assert.equal(okRes.json.ready, true);
  assert.equal(okRes.json.bootId, 'boot-healthz-1');
  assert.equal(okRes.json.pid, process.pid);

  core.dispose();
  const disposedRes = await rawReq(port, `${PREFIX}/healthz`, {
    headers: { cookie: 'dsh-auth=ok' },
  });
  assert.equal(disposedRes.status, 503);
  assert.equal(disposedRes.headers['retry-after'], '1');
  assert.equal(disposedRes.json.error.code, 'gbridge/reloading');
});

test('LAN bridge listener advertises Keep-Alive timeout=65s instead of stock Node 5s', async (t) => {
  const ctx = { get: () => null, logger: { warn: () => {} } };
  const core = createGbridgeCore(ctx, { bootId: 'boot-lan-timeouts' });
  const listener = startLanBridgeListener(core, {
    host: '127.0.0.1',
    port: 0,
    token: 'tok-lan-keepalive',
    logger: { info: () => {}, warn: () => {} },
  });
  t.after(() => {
    listener.dispose({ immediate: true });
    core.dispose();
  });

  const { port } = await listener.ready;
  const res = await rawReq(port, `${PREFIX}/healthz`, {
    headers: {
      authorization: 'Bearer tok-lan-keepalive',
      connection: 'keep-alive',
    },
  });
  assert.equal(res.status, 200);
  assert.match(
    String(res.headers['keep-alive'] || ''),
    /timeout=65/,
    `expected Keep-Alive timeout=65, got "${res.headers['keep-alive']}"`,
  );
});

test('StreamHub UDS client tolerates 10 MiB transient write burst while remote client > 8 MiB gets clean 1013 close without synchronous terminate', () => {
  const hub = new StreamHub({ bootId: 'boot-backpressure' });
  try {
    // 1) Local UDS client with 10 MiB transient burst stays connected (UDS soft=16 MiB, hard=32 MiB)
    const udsConn = createFakeWs({ writableLength: 10 * 1024 * 1024 });
    hub.attachClient(udsConn.ws, { mode: 'uds' });
    udsConn.ws.emit(
      'message',
      JSON.stringify({ op: 'hello', v: 1, clientId: 'uds-1', channels: ['session:s1'] }),
      false,
    );
    hub.publish('session:s1', 'turn.delta', { sessionId: 's1', chunk: { type: 'text', delta: 'hi' } });
    assert.equal(udsConn.closeCalls.length, 0);
    assert.equal(udsConn.ws.closed, false);

    // 2) Remote client with 9 MiB (> 8 MiB hard limit) receives clean 1013 close WITHOUT sync terminate()
    const lanConn = createFakeWs({ writableLength: 9 * 1024 * 1024 });
    hub.attachClient(lanConn.ws, { mode: 'lan' });
    lanConn.ws.emit(
      'message',
      JSON.stringify({ op: 'hello', v: 1, clientId: 'lan-1', channels: ['session:s1'] }),
      false,
    );
    hub.publish('session:s1', 'turn.delta', { sessionId: 's1', chunk: { type: 'text', delta: 'bye' } });
    assert.equal(lanConn.closeCalls.length, 1);
    assert.equal(lanConn.closeCalls[0].code, 1013);
    assert.equal(lanConn.terminated, false, 'must NOT call synchronous terminate() after close(1013)');
  } finally {
    hub.dispose();
  }
});

test('StreamHub auto-reconnects session:* upstream stream on unexpected error while subscribers remain attached', async () => {
  let streamOpens = 0;
  const fakeGateway = {
    has: (ep) => ep === 'session/follow',
    async openStream(_endpoint, _args, { signal } = {}) {
      streamOpens++;
      const attempt = streamOpens;
      return (async function* () {
        if (attempt === 1) {
          yield { type: 'turn/delta', data: { chunk: { type: 'text', delta: 'part-1' } } };
          throw new Error('upstream transient reset');
        }
        yield { type: 'turn/delta', data: { chunk: { type: 'text', delta: 'part-2' } } };
        await new Promise((resolve) => {
          if (signal?.aborted) return resolve();
          signal?.addEventListener('abort', resolve, { once: true });
        });
      })();
    },
  };

  const hub = new StreamHub({ bootId: 'boot-autoreconnect', gateway: fakeGateway });
  try {
    const conn = createFakeWs();
    hub.attachClient(conn.ws, { mode: 'uds' });
    conn.ws.emit(
      'message',
      JSON.stringify({
        op: 'hello',
        v: 1,
        clientId: 'c-reconnect',
        coalesceMs: 0,
        channels: ['session:sess-1'],
      }),
      false,
    );

    const deadline = Date.now() + 1500;
    while (Date.now() < deadline && streamOpens < 2) {
      await new Promise((r) => setTimeout(r, 30));
    }
    // Give attempt #2 a brief tick to yield and flush its event frame
    await new Promise((r) => setTimeout(r, 60));

    const wireStr = JSON.stringify(conn.sent);
    assert.ok(streamOpens >= 2, `expected upstream session stream to auto-reconnect, opens=${streamOpens}`);
    assert.ok(wireStr.includes('part-1'), 'expected frame from initial stream');
    assert.ok(wireStr.includes('part-2'), 'expected frame after automatic upstream reconnect');
  } finally {
    hub.dispose();
  }
});

test('GatewayAdapter.callCoalesced never re-poisons cache when invalidateCache runs during an in-flight RPC', async () => {
  let resolveFirst;
  let calls = 0;
  const adapter = new GatewayAdapter({
    get: () => ({ id: 'gw-1' }),
  });

  const p1 = adapter.callCoalesced(
    'k1',
    () => {
      calls++;
      return new Promise((resolve) => {
        resolveFirst = () => resolve({ version: 'stale-v1' });
      });
    },
    60_000,
  );
  // Wait one microtask so `Promise.resolve().then(fn)` invokes the RPC function
  await Promise.resolve();
  assert.equal(typeof resolveFirst, 'function');

  // Invalidate cache BEFORE first call finishes
  adapter.invalidateCache('k1');
  resolveFirst();
  const r1 = await p1;
  assert.equal(r1.version, 'stale-v1');

  // Next call MUST NOT read 'stale-v1' from cache — it must fetch 'fresh-v2'!
  const r2 = await adapter.callCoalesced(
    'k1',
    async () => {
      calls++;
      return { version: 'fresh-v2' };
    },
    60_000,
  );
  assert.equal(r2.version, 'fresh-v2');
  assert.equal(calls, 2);
});

test('core.dispose() preserves pidFile during live Cordis hot-reload so Android never loses live PID tracking', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gbridge-pid-'));
  const pidFile = join(dir, 'dsh.pid');
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  const ctx = {
    get: () => null,
    logger: { info: () => {}, warn: () => {}, error: () => {} },
  };
  const core = createGbridgeCore(ctx, { bootId: 'boot-pid-preserve', pidFile });

  const deadline = Date.now() + 1000;
  while (Date.now() < deadline && !existsSync(pidFile)) {
    await new Promise((r) => setTimeout(r, 20));
  }
  assert.equal(existsSync(pidFile), true, 'expected pidFile to be written atomically on core creation');
  assert.equal(readFileSync(pidFile, 'utf8').trim(), String(process.pid));

  // Simulate Cordis hot-reload disposing core while Node process stays alive
  core.dispose();

  assert.equal(
    existsSync(pidFile),
    true,
    'pidFile MUST remain intact across plugin hot-reload dispose() while process is alive',
  );
  assert.equal(readFileSync(pidFile, 'utf8').trim(), String(process.pid));
});

test('phone-tools retries ENOENT on /v1/keepalive and sends Connection: close over UDS', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gbridge-phone-retry-'));
  const phoneSock = join(dir, 'phone.sock');
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  const received = [];
  const server = createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      received.push({
        url: req.url,
        connection: req.headers.connection,
        body: chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : null,
      });
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: true }));
    });
  });
  t.after(() => {
    server.closeAllConnections?.();
    server.close();
  });

  const bus = new EventEmitter();
  const disposers = [];
  const ctx = {
    get: () => null,
    logger: { info: () => {}, warn: () => {} },
    on: (ev, fn) => {
      bus.on(ev, fn);
      return () => bus.off(ev, fn);
    },
    effect: (fn) => {
      const d = fn();
      if (typeof d === 'function') disposers.push(d);
    },
    inject: () => {},
  };

  mountPhoneTools(ctx, {
    socketPath: phoneSock,
    token: 'ptok-1',
  });
  t.after(() => {
    for (const d of disposers) d();
    // Clear any deferred 3s dispose release timer so Node test exits cleanly right away
    const pendingMap = globalThis[Symbol.for('grassbag.phone.disposeRelease')];
    if (pendingMap instanceof Map) {
      for (const timer of pendingMap.values()) clearTimeout(timer);
      pendingMap.clear();
    }
  });

  // Emit active turn immediately while UDS socket does NOT exist yet (first try hits ENOENT!)
  bus.emit('session/event', { id: 's-keep' }, { type: 'turn/start', data: { turnId: 't-keep-1' } });

  // Bring up UDS daemon 50ms later — phone-tools retry (80/200/500ms) MUST deliver keepalive!
  await new Promise((r) => setTimeout(r, 50));
  await new Promise((r) => server.listen(phoneSock, r));

  const deadline = Date.now() + 2000;
  while (Date.now() < deadline && received.length === 0) {
    await new Promise((r) => setTimeout(r, 30));
  }

  assert.ok(received.length >= 1, 'expected /v1/keepalive to succeed via ENOENT retry');
  assert.equal(received[0].url, '/v1/keepalive');
  assert.equal(received[0].connection, 'close');
  assert.equal(received[0].body.active, true);
});
