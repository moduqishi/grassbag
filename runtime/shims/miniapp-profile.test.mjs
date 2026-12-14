import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:net';
import { request } from 'node:http';
import { createRequire } from 'node:module';
import { randomUUID } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as wait } from 'node:timers/promises';
import test from 'node:test';

const root = fileURLToPath(new URL('../..', import.meta.url));
const read = path => readFileSync(join(root, path), 'utf8');
const kotlin = 'app/android/app/src/main/kotlin/dev/grassbag/grassbag/';
const controller = read(kotlin + 'RuntimeController.kt');
const bundle = read('runtime/scripts/build-runtime-bundle.sh').split('"$BRIDGE_STAGE/cordis.patch.yml" <<\'EOF\'\n')[1].split('\nEOF')[0];
const row = 'grassbag-android-gbridge';
const project = process.env.GRASSBAG_DSH_TEST_ROOT;
const udsRequired = process.env.GRASSBAG_DSH_TEST_UDS === '1';
const socketRoot = process.env.GRASSBAG_DSH_SOCKET_ROOT;

test('Android first extraction and both runtime modes assign one stable bridge identity', () => {
  const patch = read(kotlin + 'AndroidBridgePatch.kt');
  assert.equal(bundle, '- insert:\n  - id: ' + row + '\n    name: /opt/dsh-slots/current/dsh-gbridge/lib/index.js');
  assert.ok(patch.includes('const val ID = "' + row + '"'));
  assert.ok(patch.includes('- insert:\\n  - id: $ID\\n    name: /opt/dsh-slots/$slot/dsh-gbridge/lib/index.js'));
  assert.match(controller, /AndroidBridgePatch\.prefix\(currentCordisPatchHeader\(includeWebUiBundles\), resolvedSlot\)/);
  assert.match(controller, /AndroidBridgePatch\.matches\(reader, wantHeader, resolvedSlot\)/);
});

async function until(check, reason) {
  for (let i = 0; i < 240; i++) {
    const value = check();
    if (value) return value;
    await wait(50);
  }
  assert.fail(reason);
}

async function freePort() {
  const s = createServer();
  await new Promise((ok, fail) => s.once('error', fail).listen(0, '127.0.0.1', ok));
  const port = s.address().port;
  await new Promise(ok => s.close(ok));
  return port;
}

// A bare ToolExecutionPipeline test cannot catch registry replacement between
// the AgentLoop's model request and dispatch. Exercise real session creation,
// profile reconfiguration, a connected app, and a scoped second turn.
for (const mode of ['slim', 'full', 'desktop']) {
  const local = mode !== 'desktop';
  const uds = local && udsRequired;
  test(`first and subsequent miniapp_list keep the same profile and socket: ${mode} (${uds ? 'uds' : 'web'})`, {
    skip: !project && 'Set GRASSBAG_DSH_TEST_ROOT to an isolated DSH installation',
    timeout: 60000,
  }, async t => {
    const req = createRequire(resolve(project, 'package.json'));
    const WebSocket = req('ws');
    const work = mkdtempSync(join(socketRoot ?? '/tmp', 'gb-preset-'));
    const home = join(work, 'home');
    const file = join(work, 'trace');
    const sock = join(work, 'b.sock');
    const secret = join(work, 'one-use.json');
    const key = randomUUID();
    mkdirSync(home);
    let ws, child;
    t.after(async () => {
      ws?.terminate();
      if (child && child.exitCode == null && child.signalCode == null) {
        child.kill('SIGTERM');
        for (let i = 0; i < 40 && child.exitCode == null && !child.signalCode; i++) await wait(50);
        if (child.exitCode == null && !child.signalCode) child.kill('SIGKILL');
      }
      rmSync(work, { force: true, recursive: true });
    });
    const entry = join(root, 'packages/dsh-gbridge/lib/index.js');
    const overlay = local
      ? bundle.replace('/opt/dsh-slots/current/dsh-gbridge/lib/index.js', JSON.stringify(entry))
      : read('packages/dsh-gbridge/cordis.patch.yml').trimEnd().replace('name: dsh-gbridge', 'name: ' + JSON.stringify(entry));
    const pad = local ? '  ' : '    ';
    const adapter = join(work, 'adapter.mjs');
    writeFileSync(adapter, read('runtime/scripts/fixtures/offline-agent.mjs').replace(
      "'@deepseek-ai/dsh-llm'", JSON.stringify(req.resolve('@deepseek-ai/dsh-llm'))));
    const disable = ['ALWAYS_DISABLED_ANDROID_PLUGINS', ...(mode === 'slim' ? ['SLIM_NATIVE_DISABLED_BROWSER_PLUGINS'] : [])]
      .flatMap(field => [...controller.split('val ' + field + ' = listOf(')[1].split(')')[0].matchAll(/"([a-z0-9-]+)"/g)].map(m => m[1]));
    const patch = join(work, 'fixture.yml');
    writeFileSync(patch, [
      overlay, pad + '- id: offline-model', pad + '  name: ' + JSON.stringify(adapter),
      '- id: agent-default-model', '  config:', '    provider: offline-only', '    model: synthetic',
      ...[...new Set([...disable, 'session-title-llm'])].map(id => '- id: ' + id + '\n  disabled: true'), '',
    ].join('\n'));
    const guard = join(work, 'offline.mjs');
    writeFileSync(guard, 'globalThis.fetch = async () => { throw new Error("offline fixture"); };');
    if (uds) writeFileSync(secret, JSON.stringify({ token: key }), { mode: 0o600 });
    const port = await freePort();
    let output = '';
    child = spawn(process.execPath, [
      '--import=' + guard, ...(local ? ['--import=' + join(root, 'runtime/shims/android-shim.mjs')] : []),
      join(resolve(project), 'node_modules/@deepseek-ai/dsh/lib/bin.js'),
      'web', '--patch', patch, '--', '--no-open', '--host', '127.0.0.1', '--port', String(port),
    ], { cwd: work, stdio: ['ignore', 'pipe', 'pipe'], env: {
      PATH: process.env.PATH, TMPDIR: work, HOME: work, DSH_HOME: home, GRASSBAG_TRACE: file,
      GBRIDGE_LAN_ENABLED: '0', GBRIDGE_MDNS: '0',
      ...(socketRoot ? {
        NODE_OPTIONS: process.env.NODE_OPTIONS,
        GRASSBAG_DSH_SOCKET_ROOT: socketRoot,
      } : {}),
      ...(local ? { GBRIDGE_LOCAL_ANDROID: '1', GBRIDGE_DSH_BOOT: '1' } : {}),
      ...(uds ? { GBRIDGE_UNIX_SOCKET: sock, GBRIDGE_SECRETS_FILE: secret } : {}),
    } });
    for (const stream of [child.stdout, child.stderr]) stream.on('data', c => { output += c; });
    const url = await until(() => output.match(/http:\/\/127\.0\.0\.1:\d+\/\?token=\S+/)?.[0], 'isolated profile did not start');
    assert.equal(new URL(url).port, String(port));
    let headers;
    if (uds) {
      await until(() => existsSync(sock) && (statSync(sock).mode & 0o777) === 0o600,
        'private 0600 UDS required but unavailable');
      const denied = await new Promise((ok, fail) => {
        const req = request({ socketPath: sock, path: '/gbridge/v1/capabilities' }, res => {
          res.resume();
          ok(res.statusCode);
        });
        req.once('error', fail);
        req.setTimeout(5000, () => req.destroy(new Error('fixture UDS timeout')));
        req.end();
      });
      assert.equal(denied, 401, 'UDS without fixture credential must fail closed');
      headers = { authorization: 'Bearer ' + key };
    } else {
      // Both carriers must still refuse requests before an authenticated login.
      const origin = 'http://127.0.0.1:' + port;
      for (const route of ['/gbridge/v1/capabilities', '/gbridge/ui']) {
        const response = await fetch(origin + route, { redirect: 'manual' });
        await response.body?.cancel();
        assert.ok([401, 403].includes(response.status), route + ' before login: ' + response.status);
      }
      const denied = await new Promise((ok, fail) => {
        const client = new WebSocket('ws://127.0.0.1:' + port + '/gbridge/v1/stream', { handshakeTimeout: 5000 });
        client.once('error', fail);
        client.once('unexpected-response', (_, res) => { res.resume(); ok(res.statusCode); });
        client.once('open', () => { client.terminate(); fail(new Error('unauthenticated connection opened')); });
      });
      assert.ok([401, 403].includes(denied), 'socket before login: ' + denied);
      const login = await fetch(url, { redirect: 'manual' });
      const cookie = login.headers.getSetCookie().map(v => v.split(';')[0]).find(v => v.startsWith('dsh-auth-'));
      assert.ok(cookie);
      headers = { cookie };
      const dashboard = await fetch(origin + '/gbridge/ui', { headers, redirect: 'manual' });
      await dashboard.body?.cancel();
      assert.equal(dashboard.status, 200);
      assert.match(dashboard.headers.get('content-type') ?? '', /^text\/html/);
    }
    async function call(path, data) {
      const body = data && JSON.stringify(data);
      return new Promise((ok, fail) => {
        const r = request({
          ...(uds ? { socketPath: sock } : { host: '127.0.0.1', port }),
          method: body ? 'POST' : 'GET', path: '/gbridge/v1/' + path,
          headers: { ...headers, ...(body && { 'content-type': 'application/json', 'content-length': Buffer.byteLength(body) }) },
        }, res => {
          let result = '';
          res.setEncoding('utf8');
          res.on('data', chunk => { result += chunk; });
          res.on('end', () => {
            if (res.statusCode >= 400) return fail(new Error(path.split('/')[0] + ' returned ' + res.statusCode));
            try { ok(JSON.parse(result)); } catch (e) { fail(e); }
          });
        });
        r.once('error', fail);
        r.setTimeout(10000, () => r.destroy(new Error('fixture RPC timeout')));
        r.end(body);
      });
    }
    const trace = () => existsSync(file) ? readFileSync(file, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse) : [];
    const routes = [];
    const policies = [];
    let failure, welcome;
    ws = new WebSocket((uds ? 'ws+unix://' + sock + ':' : 'ws://127.0.0.1:' + port) + '/gbridge/v1/stream', { headers });
    ws.on('error', e => { failure = e; });
    ws.on('open', () => ws.send(JSON.stringify({ op: 'hello', clientId: 'grassbag-test', v: 1, channels: ['host', 'miniapp:v2'] })));
    ws.on('message', async raw => {
      const frame = JSON.parse(String(raw));
      if (frame.op === 'welcome') welcome = true;
      if (frame.type !== 'miniapp.rpc') return;
      try {
        const { callId, op, sessionId } = frame.data;
        assert.equal(op, 'list');
        routes.push(sessionId);
        policies.push(frame.data.sessionPolicy);
        const reply = await call('miniapps/rpc-result', { callId, result: { ok: true, apps: [{ name: 'fixture-result' }], skills: [] } });
        assert.equal(reply.resolved, true);
      } catch (e) { failure = e; }
    });
    await until(() => welcome || failure, 'client did not connect');
    if (failure) throw failure;
    const boot = (await call('capabilities')).bootId;
    assert.ok(boot);
    const catalog = await call('miniapps/catalog', { apps: [], skills: [] });
    assert.ok(catalog.capabilities.ready && catalog.capabilities.tools.includes('miniapp_list'));
    let sid;
    for (const [index, text] of ['给我做个小程序', '继续修改', '给我做个小程序'].entries()) {
      if (index !== 1) {
        // Isolated offline model can only request list. Exercise both
        // policies in this throwaway DSH home, never a user profile.
        const session = await call('sessions', { permission: index === 2 ? 'danger-full-access' : 'workspace-write',
          presetId: 'standard', provider: 'offline-only', model: 'synthetic' });
        sid = session.sessionId ?? session.session?.sessionId ?? session.session?.id ?? session.id;
        assert.ok(sid);
      }
      await call('sessions/' + sid + '/messages', { text, mode: 'auto', clientRequestId: randomUUID() });
      const result = await until(() => trace()[index] ?? failure, 'no model tool result');
      if (failure) throw failure;
      assert.deepEqual(result, { advertised: true, unknown: false, live: true });
      assert.equal((await call('capabilities')).bootId, boot);
      assert.equal(routes[index], sid);
      assert.equal(ws.readyState, WebSocket.OPEN);
    }
    assert.equal(routes.length, 3);
    assert.deepEqual(policies, [undefined, undefined, 'full']);
    assert.notEqual(routes[0], routes[2]);

    // Exercise the installed core, actual profile and real HTTP/UDS transport.
    // A held offline turn must not claim either of the two identical prompts.
    for (const ephemeral of [false, true]) {
      await t.test('queue stop: real keepInbox, ephemeral=' + ephemeral, async () => {
        const created = await call('sessions', { permission: 'workspace-write', presetId: 'standard',
          provider: 'offline-only', model: 'synthetic', ephemeral });
        const session = created.session;
        const sessionId = session.sessionId ?? session.id;
        const lease = ephemeral ? { ephemeralLease: session.ephemeralLease } : {};
        const sessionPath = 'sessions/' + sessionId + '/';
        const query = ephemeral ? '?ephemeral=true' : '';
        if (ephemeral) assert.ok(lease.ephemeralLease);
        const send = (text, mode) => call(sessionPath + 'messages' + query,
          { text, mode, clientRequestId: randomUUID(), ...lease });
        rmSync(file + '.resume', {force: true});
        writeFileSync(file + '.hold', '');
        const start = trace().length;
        await send('hold-queue-stop-fixture', 'auto');
        await until(() => trace().slice(start).some(row => row.waitingForStop), 'offline turn did not open');
        await send('same', 'queue');
        const queued = await send('same', 'queue');
        const expectedQueue = queued.queue.map(({ id, rpcId }) => ({ id, rpcId }));
        assert.equal(expectedQueue.length, 2);
        assert.notEqual(expectedQueue[0].rpcId, expectedQueue[1].rpcId);
        writeFileSync(file + '.resume', '');
        const stop = await call(sessionPath + 'cancel' + query, lease);
        assert.equal(stop.result.accepted, true);
        assert.deepEqual(stop.queue.map(({id, rpcId}) => ({id, rpcId})), expectedQueue);
        // keepInbox parks the queue after a stop. Only the user's NEXT
        // normal prompt wakes the real loop; the client never resubmits it.
        const rows = () => trace().slice(start).filter(row => row.resumed).length;
        const page = async (ready) => {
          for (let i = 0; i < 100; i++) {
            const current = await call(sessionPath + 'turns');
            if (ready(current)) return current;
            await wait(40);
          }
          assert.fail('the real DSH session did not settle');
        };
        const idle = await page(p => p.turns.at(-1)?.status === 'cancelled');
        assert.deepEqual(idle.queue.map(q => q.id), expectedQueue.map(q => q.id));
        assert.equal(rows(), 0);
        await send('wake', 'auto');
        const done = await page(p => p.turns.at(-1)?.userMessage?.text === 'wake' &&
            p.turns.at(-1).status === 'completed');
        assert.deepEqual(done.queue, []);
        assert.equal(rows(), 3);
        assert.deepEqual(done.turns.slice(1, 3).map(t => t.userMessage.id),
          expectedQueue.map(q => q.id));
        assert.deepEqual(done.turns.slice(1).map(t => t.userMessage.text), ['same', 'same', 'wake']);
        assert.equal((await call('capabilities')).bootId, boot);
      });
    }

    await t.test('use the real preset registry, not inactive profile bundle copies', async () => {
      const listed = async () => (await call('presets')).presets;
      const before = await listed();
      const builtin = before.presets.find(p => p.id === 'standard');
      const alternative = before.presets.find(p => p.id === 'minimal');
      assert.equal(builtin?.enabled, true, 'the active Standard preset is available');
      assert.equal(alternative?.enabled, true, 'the active Minimal preset is available');
      assert.equal(before.selectedDefault, 'standard');

      const localPreset = await call('presets', {
        id: 'offline-role-test', name: 'Offline role fixture',
        personaPrefix: 'Return a short plain-language acknowledgement.',
      });
      assert.equal(localPreset.preset.id, 'offline-role-test');
      const imported = (await listed()).presets.find(p => p.id === 'offline-role-test');
      assert.equal(imported.enabled, true);
      assert.equal(imported.pendingRestart, false);

      for (const id of ['offline-role-test', 'minimal', 'standard']) {
        const result = await call('presets/select', { agentPreset: id });
        assert.equal(result.scope, 'default');
        assert.equal(result.agentPreset, id);
        assert.equal((await listed()).selectedDefault, id,
          'fresh GrassBag catalogue must retain the actual DSH selection');
      }
      const blank = await call('sessions', {
        permission: 'workspace-write', presetId: 'standard',
        provider: 'offline-only', model: 'synthetic',
      });
      const sid = blank.session.sessionId ?? blank.session.id;
      assert.ok(sid);
      const changed = await call('presets/select', { sessionId: sid, agentPreset: 'minimal' });
      assert.equal(changed.scope, 'session');
      assert.equal(changed.result, 'minimal');
      assert.equal((await listed()).selectedDefault, 'standard',
        'session-only bridge selection does not change the host default');
    });
  });
}
