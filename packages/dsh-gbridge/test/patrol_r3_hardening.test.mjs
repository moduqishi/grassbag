import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { createServer } from 'node:http';
import { mkdtempSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { StreamHub, createAsyncQueue } from '../lib/stream-hub.js';
import { GatewayAdapter } from '../lib/gateway.js';
import { Router, sendError, sendJson } from '../lib/http-util.js';
import { SessionNormalizer } from '../lib/normalizer.js';
import { registerSystemDomain } from '../lib/domains/system.js';
import { registerWorkspaceDomain } from '../lib/domains/workspace.js';
import { registerChatAndInteractionsDomain } from '../lib/domains/chat.js';
import { mountMiniAppTools } from '../lib/miniapp-tools.js';
import { mountPhoneTools } from '../lib/phone-tools.js';

function createFakeWs() {
  const ws = new EventEmitter();
  const sent = [];
  const closeCalls = [];
  ws.closed = false;
  ws.writableLength = 0;
  ws.sendJson = (obj) => { sent.push(obj); return true; };
  ws.sendText = (txt) => {
    try { sent.push(JSON.parse(txt)); } catch { sent.push(txt); }
    return true;
  };
  ws.ping = () => {};
  ws.close = (code, reason) => {
    ws.closed = true;
    closeCalls.push({ code, reason });
    ws.emit('close', code, reason);
  };
  ws.terminate = () => {
    ws.closed = true;
    ws.emit('close', 1006, 'terminated');
  };
  return { ws, sent, closeCalls };
}

async function startRouterServer(router, peer = { id: 'p-test', signal: new AbortController().signal }) {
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
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const { port } = server.address();
  return {
    port,
    close: () => new Promise((r) => {
      server.closeAllConnections?.();
      server.close(() => r());
    }),
  };
}

async function waitUntil(pred, timeoutMs = 2000, stepMs = 15) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (pred()) return true;
    await new Promise((r) => setTimeout(r, stepMs));
  }
  return pred();
}

// ---------------------------------------------------------------------------
// 1. [P0] StreamHub zombie deaf stream recovery during grace period
// ---------------------------------------------------------------------------
test('P0 StreamHub restarts upstream session pump when client reconnects after reconnectTimer fired with 0 subscribers', async () => {
  let streamOpens = 0;
  const fakeGateway = {
    has: (ep) => ep === 'session/follow',
    resolvePeer: () => ({ id: 'fresh-peer' }),
    async openStream(_endpoint, _args, { signal } = {}) {
      streamOpens += 1;
      const attempt = streamOpens;
      return (async function* () {
        if (attempt === 1) {
          yield { type: 'turn/delta', data: { chunk: { type: 'text', delta: 'from-stream-1' } } };
          throw new Error('transient upstream drop');
        }
        yield { type: 'turn/delta', data: { chunk: { type: 'text', delta: 'from-stream-2-recovered' } } };
        await new Promise((resolve) => {
          if (signal?.aborted) return resolve();
          signal?.addEventListener('abort', resolve, { once: true });
        });
      })();
    },
  };

  const hub = new StreamHub({ bootId: 'boot-zombie-fix', gateway: fakeGateway });
  try {
    const c1 = createFakeWs();
    hub.attachClient(c1.ws, { mode: 'uds' });
    c1.ws.emit(
      'message',
      JSON.stringify({ op: 'hello', v: 1, clientId: 'c1', coalesceMs: 0, channels: ['session:s-zombie'] }),
      false,
    );

    // Wait until stream #1 has errored and scheduled entry.reconnectTimer (200ms)
    const enteredReconnect = await waitUntil(() => {
      const entry = hub.upstreamStreams.get('session:s-zombie');
      return Boolean(entry && entry.reconnectTimer && !entry.pumpRunning);
    }, 1000, 10);
    assert.equal(enteredReconnect, true, 'expected entry to schedule reconnectTimer after stream #1 drop');

    // Last subscriber disconnects BEFORE reconnectTimer fires -> enters grace releaseTimer
    c1.ws.close(1000, 'mobile background');
    const entryAfterDisconnect = hub.upstreamStreams.get('session:s-zombie');
    assert.ok(entryAfterDisconnect, 'entry should stay in grace period');
    assert.equal(entryAfterDisconnect.subscribers.size, 0);
    assert.ok(entryAfterDisconnect.releaseTimer, 'expected grace releaseTimer');

    // Wait for reconnectTimer (200ms) to fire while subscribers.size === 0
    const timerFired = await waitUntil(() => {
      const entry = hub.upstreamStreams.get('session:s-zombie');
      return !entry || entry.reconnectTimer === null;
    }, 1000, 15);
    assert.equal(timerFired, true, 'expected reconnectTimer to have fired');
    assert.equal(streamOpens, 1, 'must not open stream #2 while 0 subscribers are attached');
    const entryIdle = hub.upstreamStreams.get('session:s-zombie');
    if (entryIdle) {
      assert.equal(entryIdle.pumpRunning, false);
    }

    // Client 2 reconnects within the grace period: MUST restart runPump() instead of reusing a zombie entry!
    const c2 = createFakeWs();
    hub.attachClient(c2.ws, { mode: 'uds' });
    c2.ws.emit(
      'message',
      JSON.stringify({ op: 'hello', v: 1, clientId: 'c2', coalesceMs: 0, channels: ['session:s-zombie'] }),
      false,
    );

    const recovered = await waitUntil(
      () => streamOpens >= 2 && JSON.stringify(c2.sent).includes('from-stream-2-recovered'),
      1500,
      15,
    );
    assert.equal(recovered, true, `expected recovered frame on reconnected client, opens=${streamOpens}`);
    const entryRecovered = hub.upstreamStreams.get('session:s-zombie');
    assert.equal(entryRecovered?.pumpRunning, true);
  } finally {
    hub.dispose();
  }
});

// ---------------------------------------------------------------------------
// 2. [P1] Duplicate hello idempotency guard
// ---------------------------------------------------------------------------
test('P1 StreamHub rejects duplicate hello without re-running replay or onClientWelcomed', () => {
  const hub = new StreamHub({ bootId: 'boot-dup-hello' });
  try {
    let welcomedCalls = 0;
    hub.onClientWelcomed = () => { welcomedCalls += 1; };
    hub.publish('host', 'host.notice', { msg: 'event-before-hello' });

    const conn = createFakeWs();
    hub.attachClient(conn.ws, { mode: 'lan' });

    conn.ws.emit(
      'message',
      JSON.stringify({ op: 'hello', v: 1, clientId: 'dup-client', channels: ['host'] }),
      false,
    );
    assert.equal(welcomedCalls, 1);
    assert.equal(conn.sent.filter((f) => f.op === 'welcome').length, 1);

    const countBefore = conn.sent.length;
    conn.ws.emit(
      'message',
      JSON.stringify({
        op: 'hello',
        v: 1,
        clientId: 'dup-client',
        lastBootId: 'boot-dup-hello',
        resumeFromSeq: 0,
        channels: ['host'],
      }),
      false,
    );

    assert.equal(welcomedCalls, 1, 'onClientWelcomed must not fire a second time');
    const newFrames = conn.sent.slice(countBefore);
    assert.equal(newFrames.length, 1);
    assert.equal(newFrames[0].op, 'error');
    assert.equal(newFrames[0].code, 'gbridge/already_welcomed');
    assert.equal(conn.sent.filter((f) => f.op === 'welcome').length, 1);
  } finally {
    hub.dispose();
  }
});

// ---------------------------------------------------------------------------
// 3. [P1] createAsyncQueue backpressure + term.input/term.resize ownership check
// ---------------------------------------------------------------------------
test('P1 createAsyncQueue enforces maxItems & maxBytes backpressure and StreamHub enforces term.input subscription', async () => {
  // Unit-test createAsyncQueue directly
  const ac = new AbortController();
  const q = createAsyncQueue(ac.signal, { maxItems: 2, maxBytes: 180 });
  assert.deepEqual(q.push({ type: 'write', data: 'abc' }), { ok: true });
  assert.deepEqual(q.push({ type: 'write', data: 'def' }), { ok: true });
  assert.deepEqual(q.push({ type: 'write', data: 'ghi' }), { ok: false, reason: 'backpressure' });

  const iter = q[Symbol.asyncIterator]();
  const first = await iter.next();
  assert.equal(first.value.data, 'abc');
  // Single item exceeding maxBytes must also fail with backpressure
  assert.deepEqual(q.push({ type: 'write', data: 'x'.repeat(200) }), { ok: false, reason: 'backpressure' });
  ac.abort();
  assert.deepEqual(q.push({ type: 'write', data: 'z' }), { ok: false, reason: 'closed' });

  // Integration test on StreamHub: subscription enforcement + backpressure error frame
  let capturedUplink = null;
  const fakeGateway = {
    has: (ep) => ep === 'terminal/attach',
    async openStream(_ep, _args, { signal, uplink } = {}) {
      capturedUplink = uplink;
      return (async function* () {
        await new Promise((resolve) => {
          if (signal?.aborted) return resolve();
          signal?.addEventListener('abort', resolve, { once: true });
        });
      })();
    },
  };

  const hub = new StreamHub({
    bootId: 'boot-term-guard',
    gateway: fakeGateway,
    uplinkMaxItems: 2,
    uplinkMaxBytes: 256,
  });
  try {
    const owner = createFakeWs();
    const outsider = createFakeWs();
    hub.attachClient(owner.ws, { mode: 'lan' });
    hub.attachClient(outsider.ws, { mode: 'lan' });

    owner.ws.emit(
      'message',
      JSON.stringify({ op: 'hello', v: 1, clientId: 'owner', channels: ['terminal:agent1:t1'] }),
      false,
    );
    outsider.ws.emit(
      'message',
      JSON.stringify({ op: 'hello', v: 1, clientId: 'outsider', channels: ['host'] }),
      false,
    );
    await waitUntil(() => capturedUplink !== null, 500, 10);

    // Outsider tries to inject input & resize into owner's terminal -> must be rejected!
    outsider.ws.emit('message', JSON.stringify({ op: 'term.input', terminalId: 't1', data: 'rm -rf /\n' }), false);
    outsider.ws.emit('message', JSON.stringify({ op: 'term.resize', terminalId: 't1', cols: 120, rows: 40 }), false);
    const outsiderErrors = outsider.sent.filter((f) => f.op === 'error');
    assert.equal(outsiderErrors.length, 2);
    assert.equal(outsiderErrors[0].code, 'terminal/not_subscribed');
    assert.equal(outsiderErrors[1].code, 'terminal/not_subscribed');
    assert.equal(capturedUplink.size, 0, 'unauthorized term.input must never reach uplink');

    // Owner pushes up to maxItems=2, 3rd triggers explicit backpressure error without advancing seq
    owner.ws.emit('message', JSON.stringify({ op: 'term.input', terminalId: 't1', data: '1' }), false);
    owner.ws.emit('message', JSON.stringify({ op: 'term.input', terminalId: 't1', data: '2' }), false);
    owner.ws.emit('message', JSON.stringify({ op: 'term.input', terminalId: 't1', data: '3' }), false);
    assert.equal(capturedUplink.size, 2);
    const bpErrors = owner.sent.filter((f) => f.op === 'error' && f.code === 'terminal/backpressure');
    assert.equal(bpErrors.length, 1);
    assert.equal(hub.upstreamStreams.get('terminal:agent1:t1')?.uplinkSeq, 2);
  } finally {
    hub.dispose();
  }
});

// ---------------------------------------------------------------------------
// 4. [P1] POST /account/completeCallback SSRF, 503 on missing wsInfo.port, path guard & body cancel
// ---------------------------------------------------------------------------
test('P1 POST /account/completeCallback returns 503 when webServer port missing and blocks SSRF ports/paths', async (t) => {
  let evilHits = 0;
  const evilServer = createServer((_req, res) => {
    evilHits += 1;
    res.writeHead(200);
    res.end('evil-secret');
  });
  await new Promise((r) => evilServer.listen(0, '127.0.0.1', r));
  const evilPort = evilServer.address().port;
  t.after(() => new Promise((r) => { evilServer.closeAllConnections?.(); evilServer.close(r); }));

  const wsHits = [];
  const webServer = createServer((req, res) => {
    wsHits.push(req.url);
    res.writeHead(200, { 'content-type': 'text/plain' });
    res.end('ok-callback-body-' + 'a'.repeat(4096));
  });
  await new Promise((r) => webServer.listen(0, '127.0.0.1', r));
  const wsPort = webServer.address().port;
  t.after(() => new Promise((r) => { webServer.closeAllConnections?.(); webServer.close(r); }));

  let exposedWsPort = null;
  const mockCtx = {
    get(key) {
      if (key === 'webServer' && exposedWsPort) {
        return { port: exposedWsPort, origin: `http://127.0.0.1:${exposedWsPort}` };
      }
      if (key === 'typertGateway') {
        return {
          claimsEndpoint: (ep) => ep === 'account/getState',
          collectSrcClaims: () => ['account/getState'],
          operatorPeer: () => ({ id: 'op' }),
          async dispatchRpc() { return { ok: true, value: { status: 'signed-in' } }; },
        };
      }
      return null;
    },
  };
  const gateway = new GatewayAdapter(mockCtx);
  const router = new Router();
  registerSystemDomain(router, {
    ctx: mockCtx,
    gateway,
    hub: { publish: () => {} },
  });
  const srv = await startRouterServer(router);
  t.after(() => srv.close());

  const postCb = (callbackUrl) =>
    fetch(`http://127.0.0.1:${srv.port}/gbridge/v1/account/completeCallback`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ callbackUrl }),
    });

  // Case A: wsInfo.port is absent -> must return 503 and NOT hit evilPort!
  const res503 = await postCb(`http://127.0.0.1:${evilPort}/oauth/deepseek/callback?code=1`);
  assert.equal(res503.status, 503);
  const body503 = await res503.json();
  assert.equal(body503.error.code, 'gbridge/webserver_unavailable');
  assert.equal(evilHits, 0);

  // Case B: wsInfo.port is present -> mismatched port rejected 403
  exposedWsPort = wsPort;
  const resPort = await postCb(`http://127.0.0.1:${evilPort}/oauth/deepseek/callback?code=1`);
  assert.equal(resPort.status, 403);
  assert.equal(evilHits, 0);

  // Case C: disallowed path & traversal rejected 403
  const resBadPath = await postCb(`http://127.0.0.1:${wsPort}/admin/shutdown`);
  assert.equal(resBadPath.status, 403);
  const resTrav = await postCb(`http://127.0.0.1:${wsPort}/oauth/%2e%2e/admin`);
  assert.equal(resTrav.status, 403);
  assert.equal(wsHits.length, 0);

  // Case D: valid loopback callback succeeds 200 and cancels response body cleanly
  const resOk = await postCb(`http://127.0.0.1:${wsPort}/oauth/deepseek/callback?code=ok`);
  assert.equal(resOk.status, 200);
  const bodyOk = await resOk.json();
  assert.equal(bodyOk.ok, true);
  assert.equal(bodyOk.callbackStatus, 200);
  assert.deepEqual(wsHits, ['/oauth/deepseek/callback?code=ok']);
});

// ---------------------------------------------------------------------------
// 5. [P2] GET /plugins/detail-file rejects directories (400) and >2 MiB files (413)
// ---------------------------------------------------------------------------
test('P2 GET /plugins/detail-file returns 400 on directories, 413 on >2MiB files, and 200 on normal files', async (t) => {
  const tmpRoot = mkdtempSync(join(tmpdir(), 'gb-detail-file-'));
  t.after(() => rmSync(tmpRoot, { recursive: true, force: true }));

  const bundleDir = join(tmpRoot, 'node_modules', 'demo-plugin');
  mkdirSync(join(bundleDir, 'subdir'), { recursive: true });
  writeFileSync(join(bundleDir, 'package.json'), JSON.stringify({ name: 'demo-plugin', version: '1.0.0' }));
  writeFileSync(join(bundleDir, 'README.md'), '# Demo');
  writeFileSync(join(bundleDir, 'ok.txt'), 'hello-detail');
  writeFileSync(join(bundleDir, 'huge.bin'), Buffer.alloc(2 * 1024 * 1024 + 64, 0x61));

  const mockCtx = {
    get: (k) => (k === 'profileContext' ? { dir: tmpRoot } : null),
  };
  const gateway = new GatewayAdapter(mockCtx);
  const router = new Router();
  registerSystemDomain(router, {
    ctx: mockCtx,
    gateway,
    hub: { publish: () => {} },
  });
  const srv = await startRouterServer(router);
  t.after(() => srv.close());

  const rDir = await fetch(`http://127.0.0.1:${srv.port}/gbridge/v1/plugins/detail-file?bundle=demo-plugin&path=subdir`);
  assert.equal(rDir.status, 400);

  const rHuge = await fetch(`http://127.0.0.1:${srv.port}/gbridge/v1/plugins/detail-file?bundle=demo-plugin&path=huge.bin`);
  assert.equal(rHuge.status, 413);

  const rOk = await fetch(`http://127.0.0.1:${srv.port}/gbridge/v1/plugins/detail-file?bundle=demo-plugin&path=ok.txt`);
  assert.equal(rOk.status, 200);
  assert.equal(await rOk.text(), 'hello-detail');
});

// ---------------------------------------------------------------------------
// 6. [P1] POST /schedules validation on body.request & PATCH /schedules/:id ID authority
// ---------------------------------------------------------------------------
test('P1 POST /schedules validates body.request and PATCH /schedules/:id prevents body ID override', async (t) => {
  const calls = [];
  let exposeScheduleEdit = true;
  const mockCtx = {
    get(key) {
      if (key !== 'typertGateway') return null;
      return {
        claimsEndpoint: (ep) => ep === 'schedule/create' || ep === 'schedule/update' || (exposeScheduleEdit && ep === 'schedule/edit'),
        collectSrcClaims: () => ['schedule/create', 'schedule/update', ...(exposeScheduleEdit ? ['schedule/edit'] : [])],
        operatorPeer: () => ({ id: 'op' }),
        async dispatchRpc(ep, payload) {
          calls.push({ ep, args: payload.args });
          return { ok: true, value: ep === 'schedule/create' ? { id: 'sc-new' } : { ok: true } };
        },
      };
    },
  };
  const gateway = new GatewayAdapter(mockCtx);
  const router = new Router();
  registerWorkspaceDomain(router, { ctx: mockCtx, gateway });
  const srv = await startRouterServer(router);
  t.after(() => srv.close());

  const reqJson = async (path, method, body) => {
    const res = await fetch(`http://127.0.0.1:${srv.port}/gbridge/v1${path}`, {
      method,
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(body),
    });
    return { status: res.status, json: await res.json() };
  };

  // POST /schedules with invalid body.request must fail 400
  assert.equal((await reqJson('/schedules', 'POST', { request: {} })).status, 400);
  assert.equal((await reqJson('/schedules', 'POST', { request: ['not-object'] })).status, 400);
  assert.equal((await reqJson('/schedules', 'POST', { request: { title: 'A' } })).status, 400);
  assert.equal((await reqJson('/schedules', 'POST', { request: { title: 'A', prompt: 'B' } })).status, 400);
  assert.equal(calls.length, 0);

  // Valid body.request passes
  const okCreate = await reqJson('/schedules', 'POST', {
    request: { title: 'Nightly', prompt: 'Check logs', timing: { kind: 'every', every_seconds: 300 } },
  });
  assert.equal(okCreate.status, 201);
  assert.equal(calls.at(-1).ep, 'schedule/create');
  assert.equal(calls.at(-1).args.request.title, 'Nightly');

  // PATCH /schedules/:id with body.request.id attempting to hijack another schedule
  const patchEdit = await reqJson('/schedules/auth-id-1', 'PATCH', {
    request: { id: 'victim-id-999', action: 'delete' },
  });
  assert.equal(patchEdit.status, 200);
  assert.equal(calls.at(-1).ep, 'schedule/edit');
  assert.equal(calls.at(-1).args.request.id, 'auth-id-1', 'URL params.id MUST override body.request.id');

  // Fallback schedule/update branch also enforces authoritative params.id
  exposeScheduleEdit = false;
  const patchLegacy = await reqJson('/schedules/auth-id-2', 'PATCH', {
    id: 'victim-id-888',
    scheduleId: 'victim-id-888',
    active: false,
  });
  assert.equal(patchLegacy.status, 200);
  assert.equal(calls.at(-1).ep, 'schedule/update');
  assert.equal(calls.at(-1).args.id, 'auth-id-2');
  assert.equal(calls.at(-1).args.scheduleId, 'auth-id-2');
});

// ---------------------------------------------------------------------------
// 7. [P2] GET /attachments/:id rethrows 413 without reading 16MB a second time
// ---------------------------------------------------------------------------
test('P2 GET /attachments/:id rethrows 413 immediately without fallback duplicate read', async (t) => {
  let readStreamCalls = 0;
  let sessionAttachmentCalls = 0;
  const fakeAttRef = {
    attachmentId: 'att-huge-1',
    mediaType: 'application/pdf',
    path: 'huge.pdf',
  };
  const mockCtx = {
    get(key) {
      if (key === 'attachments') {
        return {
          async *readFileStream() {
            readStreamCalls += 1;
            const chunk = Buffer.alloc(1024 * 1024, 0x42);
            for (let i = 0; i < 20; i++) {
              yield chunk;
            }
          },
        };
      }
      if (key === 'typert') {
        return {
          local: {
            get: (ep) => (ep === 'session/attachment' ? { parameters: [{ name: 'request', wire: 'request' }] } : null),
          },
        };
      }
      if (key === 'typertGateway') {
        return {
          claimsEndpoint: (ep) => ep === 'session/page' || ep === 'session/attachment',
          collectSrcClaims: () => ['session/page', 'session/attachment'],
          operatorPeer: () => ({ id: 'op' }),
          async dispatchRpc(ep) {
            if (ep === 'session/page') {
              return {
                ok: true,
                value: {
                  records: [
                    {
                      type: 'user/message',
                      data: {
                        content: [{ type: 'file', attachment: fakeAttRef }],
                      },
                    },
                  ],
                },
              };
            }
            if (ep === 'session/attachment') {
              sessionAttachmentCalls += 1;
              return { ok: false, error: { message: 'not an image' } };
            }
            return { ok: false, error: { message: `unexpected ${ep}` } };
          },
        };
      }
      return null;
    },
  };
  const gateway = new GatewayAdapter(mockCtx);
  const router = new Router();
  registerChatAndInteractionsDomain(router, {
    ctx: mockCtx,
    gateway,
    hub: { publish: () => {}, listPendingInteractions: () => [] },
    normalizer: new SessionNormalizer(),
  });
  const srv = await startRouterServer(router);
  t.after(() => srv.close());

  const res = await fetch(`http://127.0.0.1:${srv.port}/gbridge/v1/attachments/att-huge-1?sessionId=s-att-1`);
  assert.equal(res.status, 413);
  const json = await res.json();
  assert.equal(json.error.code, 'gbridge/file_too_large');
  assert.equal(readStreamCalls, 1, 'must NOT read >16MB attachment a second time after 413');
  assert.equal(sessionAttachmentCalls, 0, 'must NOT fall back to session/attachment after 413');
});

// ---------------------------------------------------------------------------
// 8. [P1] miniapp-tools serialized atomic SKILL.md, pendingCalls cap, & disconnect fail-fast
// ---------------------------------------------------------------------------
test('P1 miniapp-tools serializes atomic SKILL.md writes, caps pendingCalls, and fails fast on client detach', async (t) => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-miniapp-r3-'));
  t.after(() => rmSync(tempHome, { recursive: true, force: true }));

  const registeredTools = new Map();
  const toolsService = {
    register(spec) {
      registeredTools.set(spec.name, spec);
      return () => registeredTools.delete(spec.name);
    },
  };
  const ctx = {
    get: (k) => (k === 'tools' ? toolsService : null),
    inject: () => () => {},
  };

  const hub = new StreamHub({ bootId: 'boot-miniapp-r3' });
  t.after(() => hub.dispose());

  const bridge = mountMiniAppTools(ctx, { hub, dshHome: tempHome, maxPendingCalls: 2 });
  t.after(() => bridge.dispose());

  // 8A: Concurrent rapid updateCatalog calls serialize cleanly and leave no stray temp files
  for (let i = 1; i <= 12; i++) {
    bridge.updateCatalog({
      apps: [{ id: `app-${i}`, name: `App ${i}` }],
      skills: [{ appId: `app-${i}`, appName: `App ${i}`, id: `sk-${i}`, name: `Skill marker-${i}` }],
    });
  }
  const skillDir = join(tempHome, 'skills', 'grassbag-miniapp-skills');
  const skillFile = join(skillDir, 'SKILL.md');
  const settled = await waitUntil(() => {
    try {
      return readFileSync(skillFile, 'utf8').includes('Skill marker-12');
    } catch {
      return false;
    }
  }, 2000, 15);
  assert.equal(settled, true, 'expected final SKILL.md content to match last updateCatalog');
  // Ensure no leftover temporary files in skillDir
  await new Promise((r) => setTimeout(r, 30));
  const filesInDir = readdirSync(skillDir);
  assert.deepEqual(filesInDir, ['SKILL.md']);

  // 8B: pendingCalls cap (maxPendingCalls = 2) + immediate fail-fast on WS client disconnect
  const clientConn = createFakeWs();
  hub.attachClient(clientConn.ws, { mode: 'lan' });
  clientConn.ws.emit(
    'message',
    JSON.stringify({ op: 'hello', v: 1, clientId: 'grassbag-ios-1', channels: ['host', 'miniapp:v2'] }),
    false,
  );

  const p1 = bridge.dispatchRpc('inspect', { appId: 'a1' }, { timeoutMs: 30_000 });
  const p2 = bridge.dispatchRpc('inspect', { appId: 'a2' }, { timeoutMs: 30_000 });
  const p3 = await bridge.dispatchRpc('inspect', { appId: 'a3' }, { timeoutMs: 30_000 });
  assert.equal(p3.ok, false);
  assert.equal(p3.code, 'overloaded');

  // Disconnect the active WS client -> p1 & p2 must fail fast (not hang 30s!)
  const t0 = Date.now();
  clientConn.ws.close(1006, 'network lost');
  const [r1, r2] = await Promise.all([p1, p2]);
  const elapsed = Date.now() - t0;
  assert.ok(elapsed < 500, `expected immediate fail-fast on disconnect, took ${elapsed}ms`);
  assert.equal(r1.ok, false);
  assert.equal(r1.code, 'client_disconnected');
  assert.equal(r2.ok, false);
  assert.equal(r2.code, 'client_disconnected');
});

// ---------------------------------------------------------------------------
// 9. [P2] phone-tools maxResponseBytes, AbortSignal retry cancellation, & keepalive exponential backoff
// ---------------------------------------------------------------------------
test('P2 phone-tools enforces response byte limit, aborts retry backoff immediately, and applies exponential keepalive backoff', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-phone-r3-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  // 9A: Oversized response rejection without retry
  const bigSock = join(dir, 'big.sock');
  let bigHits = 0;
  const bigServer = createServer((_req, res) => {
    bigHits += 1;
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ ok: true, blob: 'x'.repeat(2048) }));
  });
  await new Promise((r) => bigServer.listen(bigSock, r));
  t.after(() => new Promise((r) => { bigServer.closeAllConnections?.(); bigServer.close(r); }));

  const toolsBig = new Map();
  const ctxBig = {
    get: (k) => (k === 'tools' ? { register: (spec) => { toolsBig.set(spec.name, spec); return () => toolsBig.delete(spec.name); } } : null),
    inject: () => () => {},
  };
  const phoneBig = mountPhoneTools(ctxBig, {
    socketPath: bigSock,
    token: 'tok-big',
    maxResponseBytes: 256,
  });
  t.after(() => phoneBig.dispose());

  const screenTool = toolsBig.get('phone_screen');
  assert.ok(screenTool);
  await assert.rejects(
    () => screenTool.execute({}, {}),
    (err) => {
      assert.equal(err.code, 'ERESPONSE_TOO_LARGE');
      assert.match(String(err.message || ''), /response_too_large/i);
      return true;
    },
  );
  assert.equal(bigHits, 1, 'oversized response must not trigger retries');

  // 9B: Retry setTimeout responds immediately to AbortSignal
  const missingSock = join(dir, 'nonexistent.sock');
  const toolsAbort = new Map();
  const ctxAbort = {
    get: (k) => (k === 'tools' ? { register: (spec) => { toolsAbort.set(spec.name, spec); return () => toolsAbort.delete(spec.name); } } : null),
    inject: () => () => {},
  };
  const phoneAbort = mountPhoneTools(ctxAbort, {
    socketPath: missingSock,
    token: 'tok-abort',
  });
  t.after(() => phoneAbort.dispose());

  const ac = new AbortController();
  const tStart = Date.now();
  setTimeout(() => ac.abort(new Error('caller_cancelled')), 25);
  await assert.rejects(
    () => toolsAbort.get('phone_screen').execute({}, { signal: ac.signal }),
    /caller_cancelled|aborted/i,
  );
  const abortElapsed = Date.now() - tStart;
  assert.ok(abortElapsed < 250, `expected immediate abort during retry backoff, took ${abortElapsed}ms`);

  // 9C: keepaliveRetryTimer exponential backoff (base -> 2x -> 4x -> cap) and reset after success
  const attemptTimes = [];
  let failBudget = 4; // First 4 keepalive attempts fail -> 5th succeeds -> 6th fails (reset)
  let totalCalls = 0;
  const fakeRequest = (_opts, onRes) => {
    totalCalls += 1;
    const callIdx = totalCalls;
    const req = new EventEmitter();
    req.destroy = () => {};
    req.end = () => {
      // Only record the first call of each syncKeepaliveState cycle (not inner ENOENT retries)
      // Use HTTP 500 so callDaemon does not do inner pre-delivery retries; triggers keepaliveRetryTimer directly!
      attemptTimes.push(Date.now());
      const res = new EventEmitter();
      res.complete = true;
      const shouldFail = callIdx <= failBudget || callIdx === failBudget + 2;
      res.statusCode = shouldFail ? 500 : 200;
      queueMicrotask(() => {
        onRes(res);
        res.emit('data', Buffer.from(JSON.stringify(shouldFail ? { reason: 'busy' } : { ok: true })));
        res.emit('end');
      });
    };
    return req;
  };

  const phoneBackoff = mountPhoneTools({ get: () => null, inject: () => () => {} }, {
    socketPath: join(dir, 'backoff.sock'),
    token: 'tok-backoff',
    request: fakeRequest,
    keepaliveRetryBaseMs: 30,
    keepaliveRetryMaxMs: 100,
  });
  t.after(() => phoneBackoff.dispose());

  phoneBackoff.notifyTurnStart('sess-bo', 'turn-1');
  // Wait for 5 calls: #1(fail)->30ms->#2(fail)->60ms->#3(fail)->100ms(cap)->#4(fail)->100ms(cap)->#5(ok)
  const reached5 = await waitUntil(() => attemptTimes.length >= 5, 1500, 15);
  assert.equal(reached5, true, `expected 5 keepalive attempts, got ${attemptTimes.length}`);

  const d1 = attemptTimes[1] - attemptTimes[0]; // ~30ms
  const d2 = attemptTimes[2] - attemptTimes[1]; // ~60ms
  const d3 = attemptTimes[3] - attemptTimes[2]; // ~100ms (capped)
  const d4 = attemptTimes[4] - attemptTimes[3]; // ~100ms (capped)
  assert.ok(d2 > d1, `expected backoff growth d2(${d2}ms) > d1(${d1}ms)`);
  assert.ok(d3 >= d2 - 15 && d3 >= 75, `expected capped backoff d3(${d3}ms) near 100ms`);
  assert.ok(d4 <= 180, `expected capped backoff d4(${d4}ms) bounded near 100ms`);

  // Trigger a new failure after the successful 5th call -> backoff must reset back to base (~30ms)!
  phoneBackoff.notifyTurnStart('sess-bo-2', 'turn-2');
  const reached7 = await waitUntil(() => attemptTimes.length >= 7, 1000, 10);
  assert.equal(reached7, true, `expected 7 keepalive attempts after reset check, got ${attemptTimes.length}`);
  const dReset = attemptTimes[6] - attemptTimes[5];
  assert.ok(dReset < 80, `expected backoff reset near 30ms after success, got ${dReset}ms`);
});
