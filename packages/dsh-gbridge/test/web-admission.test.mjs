import { test } from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter, getEventListeners } from 'node:events';
import { admitRequest, createWebAdmission } from '../lib/http-util.js';
import { GatewayAdapter } from '../lib/gateway.js';
import { StreamHub } from '../lib/stream-hub.js';

function owner(controller = new AbortController()) {
  return { id: 'test', principal: { kind: 'owner' }, signal: controller.signal };
}

test('web host: only the live owner supplied by the authenticated route is authoritative', () => {
  const gate = createWebAdmission();
  const allowed = owner();
  const expired = new AbortController();
  expired.abort();
  let legacy = 0;
  const ctx = { get() { legacy++; return { admit: () => ({ peer: allowed }) }; } };
  const request = {
    url: '/gbridge/v1/capabilities',
    headers: { authorization: 'Bearer test' },
    // Untrusted fields are not the in-process PeerScope.
    peer: allowed, hostPeer: allowed,
  };
  const check = (...scope) => admitRequest(request, { ctx, bearerToken: 'test', ...gate.options(scope) });
  assert.equal(gate.auth(), 'required');
  for (const result of [
    check(), check(undefined), check(null), check({}),
    check({ ...owner(), principal: { kind: 'guest' } }),
    check({ ...owner(), principal: undefined }),
    check({ ...owner(), signal: { aborted: false } }),
    check({ ...owner(), id: '' }), check(owner(expired)),
  ]) {
    assert.equal(result.ok, false);
    assert.equal(result.status, 403);
    assert.equal(result.peer, undefined);
  }
  const approval = check(allowed);
  assert.equal(approval.ok, true);
  assert.equal(approval.peer, allowed);
  assert.equal(legacy, 0);
  // A host that delivered a peer once cannot silently fall back on a later call.
  const callback = createWebAdmission();
  assert.equal(admitRequest(request, callback.options([allowed])).peer, allowed);
  assert.equal(admitRequest(request, callback.options([])).ok, false);
});

test('legacy route still consults the connection guard; private transports still require their credential', () => {
  const gate = createWebAdmission();
  const allowed = owner();
  const request = { headers: {}, peer: allowed };
  let legacy = 0;
  function check(value) {
    const ctx = { get: () => ({ operator: allowed, admit(req) {
      assert.equal(req, request);
      legacy++;
      return value;
    } }) };
    return admitRequest(request, { ctx, ...gate.options([]) });
  }
  assert.equal(check({ rejection: 401 }).status, 401);
  assert.equal(check({ rejection: 403 }).status, 403);
  assert.equal(check({}).status, 403);
  assert.equal(check({ peer: { ...allowed, principal: { kind: 'guest' } } }).status, 403);
  assert.equal(check({ peer: allowed }).peer, allowed);
  assert.equal(legacy, 5);
  for (const mode of ['lan', 'uds']) {
    const denied = admitRequest(request, { hostPeer: allowed, bearerToken: 'test', mode });
    assert.equal(denied.status, 401);
  }
});

test('expired web identity closes only its own stream; late work cannot acquire an operator', t => {
  const hub = new StreamHub();
  t.after(() => hub.dispose());
  function connect(peer) {
    const socket = new EventEmitter();
    socket.sent = [];
    socket.sendJson = value => socket.sent.push(value);
    socket.close = code => { socket.closed = code; };
    const id = hub.attachClient(socket, { peer, mode: 'webServer' });
    return { socket, id };
  }
  const control = new AbortController();
  const original = owner(control);
  const other = owner();
  const first = connect(original);
  const next = connect(other);
  assert.equal(hub.clients.size, 2);
  control.abort();
  assert.equal(first.socket.closed, 1008);
  assert.equal(hub.clients.has(first.id), false);
  assert.equal(hub.clients.has(next.id), true);
  first.socket.emit('message', JSON.stringify({ op: 'ping' }), false);
  next.socket.emit('message', JSON.stringify({ op: 'ping' }), false);
  assert.equal(first.socket.sent.length, 0);
  assert.equal(next.socket.sent[0].op, 'pong');
  assert.equal(connect(original).id, null);
  const gateway = new GatewayAdapter({ get: name => name === 'connection' ? { operator: other } : undefined });
  assert.throws(() => gateway.resolvePeer(original), { status: 403 });
  assert.equal(gateway.resolvePeer(other), other);
  next.socket.emit('close');
  assert.equal(getEventListeners(other.signal, 'abort').length, 0);
  assert.equal(hub.clients.size, 0);
});
