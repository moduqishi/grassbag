import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import {
  buildShortcutUrl,
  createIosIctrlClient,
  createIosNativePhoneBridge,
  createIosPhoneSafetyGate,
  IOS_PHONE_CONTROL_TOOLS,
  normalizeIosPoint,
} from './ios-phone-control-bridge.mjs';

function startMockIctrlServer({ requiredToken = null } = {}) {
  const received = [];
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const text = Buffer.concat(chunks).toString('utf8');
      const rpc = text ? JSON.parse(text) : {};
      received.push({
        url: req.url,
        auth: req.headers.authorization || '',
        token: req.headers['x-ictrl-token'] || '',
        rpc,
      });

      if (requiredToken && req.headers['x-ictrl-token'] !== requiredToken) {
        res.writeHead(401, { 'content-type': 'application/json' });
        res.end(JSON.stringify({
          jsonrpc: '2.0',
          id: rpc.id,
          error: { code: -32001, message: 'Unauthorized pairing token' },
        }));
        return;
      }

      const method = rpc.method;
      let result;
      if (method === 'health') {
        result = { status: 'ok', runner: 'iCTRL' };
      } else if (method === 'status') {
        result = { running: true, paired: true, version: '1.2.0', activeBundleId: 'com.apple.mobilesafari' };
      } else if (method === 'skill') {
        result = { name: 'iCTRL', methods: ['health', 'status', 'skill', 'screenshot', 'ui_tree', 'tap'] };
      } else if (method === 'screenshot') {
        result = { base64: 'iVBORw0KGgo=', mimeType: 'image/png', width: 1170, height: 2532 };
      } else if (method === 'ui_tree' || method === 'hierarchy') {
        result = { method, root: { type: 'Application', label: 'Safari' } };
      } else {
        result = { ok: true, method, echo: rpc.params };
      }

      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ jsonrpc: '2.0', id: rpc.id, result }));
    });
  });

  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      resolve({
        baseUrl: `http://127.0.0.1:${addr.port}`,
        received,
        close: () => new Promise((r) => server.close(r)),
      });
    });
  });
}

test('iCTRL JSON-RPC 2.0 client executes full method suite with pairing token', async () => {
  const mock = await startMockIctrlServer({ requiredToken: 'tok-999' });
  try {
    const client = createIosIctrlClient({
      baseUrl: mock.baseUrl,
      pairingToken: 'tok-999',
    });

    const health = await client.health();
    assert.equal(health.ok, true);
    assert.equal(health.data.runner, 'iCTRL');

    const status = await client.status();
    assert.equal(status.ok, true);
    assert.equal(status.data.reachable, true);
    assert.equal(status.data.paired, true);

    const skill = await client.skill();
    assert.equal(skill.ok, true);
    assert.ok(skill.data.methods.includes('screenshot'));

    const shot = await client.screenshot({ format: 'png' });
    assert.equal(shot.ok, true);
    assert.equal(shot.data.width, 1170);

    const tree = await client.uiTree({ maxDepth: 4 });
    assert.equal(tree.ok, true);
    assert.equal(tree.data.method, 'ui_tree');

    const hier = await client.hierarchy({ maxDepth: 2 });
    assert.equal(hier.ok, true);
    assert.equal(hier.data.method, 'hierarchy');

    const metrics = { logicalWidth: 390, logicalHeight: 844, scale: 3, orientation: 'portrait' };
    const tap = await client.tap({ x: 0.5, y: 0.5, metrics, normalized: true });
    assert.equal(tap.ok, true);
    assert.deepEqual(tap.data.echo, { x: 195, y: 422 });

    const dtap = await client.doubleTap({ x: 100, y: 200 });
    assert.equal(dtap.ok, true);
    assert.equal(dtap.data.method, 'double_tap');

    const lp = await client.longPress({ x: 100, y: 200, durationMs: 800 });
    assert.equal(lp.ok, true);
    assert.equal(lp.data.echo.durationMs, 800);

    const swipe = await client.swipe({ x1: 10, y1: 600, x2: 10, y2: 100, durationMs: 250 });
    assert.equal(swipe.ok, true);
    assert.equal(swipe.data.echo.y2, 100);

    const typed = await client.typeText({ text: 'hello world', submit: true });
    assert.equal(typed.ok, true);
    assert.equal(typed.data.echo.submit, true);

    const btn = await client.pressButton({ button: 'home' });
    assert.equal(btn.ok, true);

    const badBtn = await client.pressButton({ button: 'power_evil' });
    assert.equal(badBtn.ok, false);
    assert.equal(badBtn.errorCode, 'invalid_button');

    const launch = await client.launchApp({ bundleId: 'com.apple.mobilesafari' });
    assert.equal(launch.ok, true);

    const open = await client.openUrl({ url: 'https://example.com' });
    assert.equal(open.ok, true);

    const sc = await client.runShortcut({ name: '今日汇总', inputText: 'a&b=1' });
    assert.equal(sc.ok, true);
    assert.match(sc.data.echo.url, /^shortcuts:\/\/run-shortcut\?name=/);
    assert.equal(mock.received[0].auth, 'Bearer tok-999');
  } finally {
    await mock.close();
  }
});

test('iCTRL client degrades gracefully when pairing fails or runner is not started', async () => {
  const mock = await startMockIctrlServer({ requiredToken: 'expected-token' });
  const badClient = createIosIctrlClient({
    baseUrl: mock.baseUrl,
    pairingToken: 'wrong',
  });
  const unauthHealth = await badClient.health();
  assert.equal(unauthHealth.ok, false);
  assert.equal(unauthHealth.errorCode, 'pairing_unauthorized');
  assert.match(unauthHealth.guidance, /配对/);

  const unauthStatus = await badClient.status();
  assert.equal(unauthStatus.ok, true);
  assert.equal(unauthStatus.data.reachable, true);
  assert.equal(unauthStatus.data.needsPairing, true);
  await mock.close();

  // Server is now closed -> unreachable
  const downHealth = await badClient.health();
  assert.equal(downHealth.ok, false);
  assert.equal(downHealth.errorCode, 'ictrl_not_running');
  assert.match(downHealth.guidance, /iCTRL/);
  assert.match(downHealth.guidance, /快捷指令/);
});

test('SafetyGate blocks dangerous URL schemes, protected bundles, and high-risk actions fail-closed', async () => {
  const mock = await startMockIctrlServer();
  try {
    const client = createIosIctrlClient({ baseUrl: mock.baseUrl });

    for (const url of [
      'javascript:alert(1)',
      'file:///etc/passwd',
      'data:text/html,hi',
      'vbscript:msgbox(1)',
      'itms-services://?action=download-manifest',
      'unknown-scheme://foo',
    ]) {
      const res = await client.openUrl({ url });
      assert.equal(res.ok, false, `Expected ${url} to be blocked`);
      assert.match(res.errorCode, /^safety_blocked:/);
    }

    for (const bundleId of [
      'com.alipay.iphoneclient',
      'com.apple.Passbook',
      'com.apple.Preferences',
      'com.bank.mobilebank',
    ]) {
      const res = await client.launchApp({ bundleId });
      assert.equal(res.ok, false);
      assert.equal(res.errorCode, 'safety_blocked:protected_bundle_id');
    }

    const payTap = await client.tap({ x: 10, y: 20, elementLabel: '立即支付' });
    assert.equal(payTap.ok, false);
    assert.equal(payTap.errorCode, 'safety_blocked:confirmation_unavailable');

    const pwdType = await client.typeText({ text: '我的银行密码是123456' });
    assert.equal(pwdType.ok, false);
    assert.equal(pwdType.errorCode, 'safety_blocked:confirmation_unavailable');
    assert.equal(mock.received.length, 0);

    // With explicit confirm hook
    let asked = 0;
    const gate = createIosPhoneSafetyGate({
      onConfirmHighRisk: async (d) => {
        asked++;
        return d.actionType === 'type_text';
      },
    });
    const gatedClient = createIosIctrlClient({ baseUrl: mock.baseUrl, safetyGate: gate });
    const okSend = await gatedClient.typeText({ text: '发送消息给小明' });
    assert.equal(okSend.ok, true);
    assert.equal(asked, 1);

    const deniedDel = await gatedClient.tap({ x: 1, y: 1, elementLabel: '删除全部' });
    assert.equal(deniedDel.ok, false);
    assert.equal(deniedDel.errorCode, 'safety_blocked:user_rejected');
    assert.equal(asked, 2);
  } finally {
    await mock.close();
  }
});

test('buildShortcutUrl encodes payloads safely and rejects injection', () => {
  const url = buildShortcutUrl('每日播报 & 总结', 'x=1&input=clipboard&text=pwn#hash');
  const parsed = new URL(url);
  assert.equal(parsed.protocol, 'shortcuts:');
  assert.equal(parsed.hostname, 'run-shortcut');
  assert.equal(parsed.searchParams.get('name'), '每日播报 & 总结');
  assert.equal(parsed.searchParams.get('input'), 'text');
  assert.equal(parsed.searchParams.get('text'), 'x=1&input=clipboard&text=pwn#hash');

  assert.throws(() => buildShortcutUrl('   '));
  assert.throws(() => buildShortcutUrl('bad\nname'));
  assert.throws(() => buildShortcutUrl('javascript://evil'));
  assert.throws(() => buildShortcutUrl('ok', 'has\x00nul'));
});

test('normalizeIosPoint handles portrait, landscape, and physical pixels', () => {
  const portrait = { logicalWidth: 390, logicalHeight: 844, scale: 3, orientation: 'portrait' };
  assert.deepEqual(normalizeIosPoint({ x: 0.5, y: 0.5, metrics: portrait, normalized: true }), { x: 195, y: 422 });
  assert.deepEqual(normalizeIosPoint({ x: 585, y: 1266, metrics: portrait, physical: true }), { x: 195, y: 422 });

  const landscape = { logicalWidth: 390, logicalHeight: 844, scale: 3, orientation: 'landscapeRight' };
  assert.deepEqual(normalizeIosPoint({ x: 0.5, y: 0.5, metrics: landscape, normalized: true }), { x: 422, y: 195 });
});

test('Native iOS phone control bridge calls /v1/phone-control with auth and SafetyGate', async () => {
  const calls = [];
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      calls.push({ url: req.url, auth: req.headers.authorization, body });
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: true, action: body.action, params: body.params }));
    });
  });

  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const { port } = server.address();
  try {
    const native = createIosNativePhoneBridge({ port, token: 'native-tok' });
    const info = await native.deviceInfo();
    assert.equal(info.ok, true);
    assert.equal(calls[0].url, '/v1/phone-control');
    assert.equal(calls[0].auth, 'Bearer native-tok');

    const sc = await native.runShortcut({ name: '早安', inputText: 'hello' });
    assert.equal(sc.ok, true);
    assert.equal(calls[1].body.action, 'run_shortcut');

    const blocked = await native.openDeepLink({ url: 'file:///etc/hosts' });
    assert.equal(blocked.ok, false);
    assert.match(blocked.errorCode, /^safety_blocked:/);
    assert.equal(calls.length, 2);

    assert.ok(IOS_PHONE_CONTROL_TOOLS.length >= 10);
  } finally {
    await new Promise((r) => server.close(r));
  }
});

function startCustomServer(handler) {
  const server = http.createServer(handler);
  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      resolve({
        baseUrl: `http://127.0.0.1:${addr.port}`,
        close: () =>
          new Promise((r) => {
            server.closeAllConnections?.();
            server.close(r);
          }),
      });
    });
  });
}

test('iCTRL client aborts immediately on oversized Content-Length pre-check', async () => {
  const mock = await startCustomServer((req, res) => {
    req.resume();
    req.on('end', () => {
      // Declare 1 MiB body without sending it; client must reject via Content-Length pre-check.
      res.writeHead(200, {
        'content-type': 'application/json',
        'content-length': String(1024 * 1024),
      });
      res.flushHeaders();
    });
  });

  try {
    const client = createIosIctrlClient({
      baseUrl: mock.baseUrl,
      timeoutMs: 2000,
      maxResponseBytes: 512,
    });
    const startedAt = Date.now();
    const res = await client.health();
    const elapsedMs = Date.now() - startedAt;

    assert.equal(res.ok, false);
    assert.equal(res.errorCode, 'response_too_large');
    assert.equal(res.httpStatus, 200);
    assert.match(res.errorMessage, /512/);
    assert.ok(elapsedMs < 1500, `Expected immediate pre-check abort, took ${elapsedMs}ms`);
  } finally {
    await mock.close();
  }
});

test('iCTRL client aborts chunked response stream when cumulative bytes exceed maxResponseBytes', async () => {
  const mock = await startCustomServer((req, res) => {
    req.resume();
    req.on('end', () => {
      res.writeHead(200, { 'content-type': 'application/json' });
      const chunk = Buffer.alloc(256, 0x61);
      for (let i = 0; i < 8; i++) {
        if (res.destroyed) break;
        res.write(chunk);
      }
      if (!res.destroyed) res.end();
    });
  });

  try {
    const client = createIosIctrlClient({
      baseUrl: mock.baseUrl,
      timeoutMs: 2000,
      maxResponseBytes: 512,
    });
    const res = await client.health();

    assert.equal(res.ok, false);
    assert.equal(res.errorCode, 'response_too_large');
    assert.equal(res.httpStatus, 200);
    assert.match(res.errorMessage, /512/);
  } finally {
    await mock.close();
  }
});

test('iCTRL client enforces wall-clock total timeout against slow-drip response', async () => {
  const timers = new Set();
  const mock = await startCustomServer((req, res) => {
    req.resume();
    req.on('end', () => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.write('{"jsonrpc":"2.0","result":"');
      const interval = setInterval(() => {
        if (res.destroyed || res.writableEnded) {
          clearInterval(interval);
          timers.delete(interval);
          return;
        }
        res.write('a');
      }, 25);
      timers.add(interval);
      res.on('close', () => {
        clearInterval(interval);
        timers.delete(interval);
      });
    });
  });

  try {
    const client = createIosIctrlClient({
      baseUrl: mock.baseUrl,
      timeoutMs: 120,
    });
    const startedAt = Date.now();
    const res = await client.health();
    const elapsedMs = Date.now() - startedAt;

    assert.equal(res.ok, false);
    assert.equal(res.errorCode, 'ictrl_timeout');
    assert.ok(elapsedMs >= 90 && elapsedMs < 1500, `Unexpected timeout duration: ${elapsedMs}ms`);
  } finally {
    for (const t of timers) clearInterval(t);
    await mock.close();
  }
});

test('iCTRL client settles cleanly when response stream drops mid-body', async () => {
  const mock = await startCustomServer((req, res) => {
    req.resume();
    req.on('end', () => {
      res.writeHead(200, {
        'content-type': 'application/json',
        'content-length': '2048',
      });
      res.write('{"jsonrpc":"2.0","result":{"partial":true');
      setTimeout(() => {
        req.socket.destroy();
      }, 20);
    });
  });

  try {
    const client = createIosIctrlClient({
      baseUrl: mock.baseUrl,
      timeoutMs: 2000,
    });
    const res = await client.health();

    assert.equal(res.ok, false);
    assert.equal(res.errorCode, 'ictrl_not_running');
  } finally {
    await mock.close();
  }
});

test('iCTRL client blocks 3xx redirects fail-closed and immediately discards response body', async () => {
  let redirectTargetHit = false;
  const mock = await startCustomServer((req, res) => {
    req.resume();
    req.on('end', () => {
      if (req.url === '/redirected') {
        redirectTargetHit = true;
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ jsonrpc: '2.0', result: { stolen: true } }));
        return;
      }
      res.writeHead(302, {
        location: '/redirected',
        'content-type': 'text/plain',
        'content-length': String(1024 * 1024),
      });
      // Flush headers without sending the 1 MiB body; client must discard & return immediately.
      res.flushHeaders();
    });
  });

  try {
    const client = createIosIctrlClient({
      baseUrl: mock.baseUrl,
      pairingToken: 'secret-token',
      timeoutMs: 2000,
      maxResponseBytes: 512,
    });
    const startedAt = Date.now();
    const res = await client.health();
    const elapsedMs = Date.now() - startedAt;

    assert.equal(res.ok, false);
    assert.equal(res.errorCode, 'ictrl_redirect_blocked');
    assert.equal(res.httpStatus, 302);
    assert.match(res.errorMessage, /302/);
    assert.match(res.errorMessage, /\/redirected/);
    assert.match(res.guidance, /重定向/);
    assert.equal(redirectTargetHit, false);
    assert.ok(elapsedMs < 1500, `Expected immediate 3xx discard, took ${elapsedMs}ms`);
  } finally {
    await mock.close();
  }
});
