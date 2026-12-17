import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { existsSync, readFileSync } from 'node:fs';
import test from 'node:test';
import { StreamHub } from '../lib/stream-hub.js';
import { miniAppSessionPolicy, mountMiniAppTools } from '../lib/miniapp-tools.js';

test('only the effective session preset can attest full access, never tool data or defaults', () => {
  const session = { id: 'ordinary', permissionPreset: 'danger-full-access', policy: 'never' };
  const context = (current, resolve = () => ({})) => ({ get: key => key === 'permissionPresets'
    ? { current, resolve, defaultPreset: 'danger-full-access' } : null });
  const full = () => 'danger-full-access';
  const effective = () => ({ sandbox: full(), approval: 'never' });
  for (const ctx of [null, {}, context(() => { throw Error('not ready'); }), context(full),
    context(full, () => ({ sandbox: full(), approval: 'ask' })),
    context(full, () => ({ sandbox: 'workspace-write', approval: 'never' })),
    context(() => 'auto', effective), context(() => 'future', effective)]) {
    assert.equal(miniAppSessionPolicy(ctx, session), undefined);
  }
  assert.equal(miniAppSessionPolicy(context(() => 'read-only'), session), 'read-only');
  assert.equal(miniAppSessionPolicy(context(full, effective), {}), undefined);
  assert.equal(miniAppSessionPolicy(context(s => s === session ? full() : 'unknown', effective), session), 'full');
});

function attach(hub, { id = 'grassbag-flutter', channels = ['host', 'miniapp:v2'], resume = false, hello = true } = {}) {
  const ws = new EventEmitter();
  ws.frames = [];
  ws.sendJson = frame => ws.frames.push(frame);
  ws.sendText = text => ws.sendJson(JSON.parse(text));
  ws.close = () => ws.emit('close');
  hub.attachClient(ws);
  if (hello) ws.emit('message', JSON.stringify({
    op: 'hello', clientId: id, channels, v: 1,
    ...(resume ? { lastBootId: hub.bootId, resumeFromSeq: 0 } : {}),
  }));
  return ws;
}

function fixture(t, { omit } = {}) {
  const hub = new StreamHub();
  const map = new Map();
  const tools = { register(def) {
    if (omit === def.name) throw new Error('not provided');
    map.set(def.name, def);
    return () => map.delete(def.name);
  }};
  const bridge = mountMiniAppTools({ get: key => key === 'tools' ? tools : null }, { hub });
  t.after(() => { bridge.dispose(); hub.dispose(); });
  return { hub, bridge, map };
}

test('a command only reaches one compatible App, never observers or reconnect replays', async t => {
  const { hub, bridge, map } = fixture(t);
  const observer = attach(hub, { id: 'observer', channels: ['host'] });
  const unready = attach(hub, { hello: false });
  assert.equal(bridge.capabilities().ready, false);
  const app = attach(hub);
  assert.equal(bridge.capabilities().ready, true);
  const pending = map.get('miniapp_call_skill').execute({ appId: 'habit', skillId: 'log', args: { count: 1 } },
    { agent: { session: { id: 'ordinary' } } });
  const request = app.frames.at(-1);
  assert.equal(request.type, 'miniapp.rpc');
  assert.equal(request.data.protocol, 2);
  assert.equal(request.data.sessionId, 'ordinary');
  assert.equal(bridge.resolveRpcResult(request.data.callId, { ok: true, count: 1 }), true);
  assert.equal(bridge.resolveRpcResult(request.data.callId, { ok: true, count: 2 }), false);
  assert.deepEqual(await pending, { ok: true, count: 1 });
  assert.equal(observer.frames.length, 1);
  assert.equal(unready.frames.length, 0);
  assert.equal(hub.ring.length, 0);
  assert.equal(hub.durableRing.length, 0);
  app.close();
  hub.publish('host', 'status', { online: true });
  const reconnected = attach(hub, { resume: true });
  assert.equal(reconnected.frames[0].resumed, true);
  assert.deepEqual(reconnected.frames.slice(1).map(f => f.type), ['status']);
});

test('preflight checks actual registration, receiver count, cancellation and private sessions', async t => {
  const { hub, bridge, map } = fixture(t, { omit: 'miniapp_test' });
  assert.equal(bridge.capabilities().tools.length, 5);
  assert.equal(bridge.capabilities().tools.includes('miniapp_test'), false);
  const build = map.get('miniapp_build');
  assert.ok(build.parameters.properties.proposalId);
  assert.equal((await build.execute({})).code, 'offline');
  const old = attach(hub, { channels: ['host'] });
  assert.equal((await build.execute({})).code, 'legacy');
  const app = attach(hub);
  assert.equal((await build.execute({})).code, 'ambiguous');
  old.close();
  assert.equal((await build.execute({}, { signal: AbortSignal.abort() })).code, 'cancelled');
  assert.equal((await bridge.dispatchRpc('test', {})).code, 'unregistered');
  hub.ephemeralSessions = { isClosedOrDeletedSession: id => id === 'closed-temp' };
  assert.equal((await build.execute({}, { agent: { session: { id: 'closed-temp' } } })).code, 'closed_session');
  assert.equal(app.frames.length, 1);
  const abort = new AbortController();
  const pending = build.execute({ proposalId: 'test-proposal' }, { signal: abort.signal });
  abort.abort();
  const response = await pending;
  assert.equal(response.retryable, false);
  assert.equal(response.code, 'cancelled');
  assert.equal(bridge.resolveRpcResult(app.frames.at(-1).data.callId, { ok: true }), false);
  assert.equal(app.frames.length, 2);
});

test('one builder contract for the installed bridge and the in-App Studio', () => {
  const file = readFileSync(new URL('../skills/grassbag-miniapp-builder/SKILL.md', import.meta.url), 'utf8');
  const source = new URL('../../../app/lib/ui_adapter/mini_app_ai_skill.dart', import.meta.url);
  if (!existsSync(source)) return; // Standalone plugin archives have no Flutter source.
  const dart = readFileSync(source, 'utf8');
  assert.ok(dart.includes("skillMarkdown = r'''" + file + "'''"));
  assert.match(file, /proposalId/);
  assert.match(file, /baseRevision/);
  assert.doesNotMatch(file, /完全兼容|全权限/);
});
