import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { setTimeout as wait } from 'node:timers/promises';
import test from 'node:test';
import { StreamHub } from '../lib/stream-hub.js';

function makeFixture(t) {
  const received = [];
  const replies = [];
  const peer = { id: 'isolated-dsh-owner' };
  const hub = new StreamHub({
    bootId: 'isolated-bridge-host',
    gateway: {
      has: () => false,
      respondRemoteEvent: async (...values) => { replies.push(values); },
    },
  });
  t.after(() => hub.dispose());
  const socket = new EventEmitter();
  socket.socket = { writableLength: 0 };
  socket.sendJson = message => received.push(message);
  socket.sendText = message => received.push(JSON.parse(message));
  socket.close = () => socket.emit('close');
  socket.ping = () => {};
  hub.attachClient(socket, { mode: 'lan', peer });
  socket.emit('message', JSON.stringify({ op: 'hello', clientId: 'isolated-phone', v: 1, channels: ['host'] }), false);
  assert.ok(received.some(frame => frame.op === 'welcome'));
  hub._eventsPeer = peer;
  hub._eventsAbort = new AbortController();
  hub._handleHostEventFrame({ type: 'ready', clientId: 'defined-official-upstream' });
  const approvals = () => received.filter(frame => frame.type === 'interaction.requested');
  return { hub, approvals, replies };
}

const request = (toolName = 'phone_scroll', sessionId = 'synthetic-chat') => ({
  agentId: sessionId,
  type: 'waterfall',
  event: 'approval/request',
  eventId: 'defined-phone-step-id',
  request: {
    toolName,
    sessionId,
    turnId: 'synthetic-active-turn',
    args: { target: 'fixture-reading-app', displayId: 0, direction: 'down' },
    authorizationScope: { permissionPreset: 'workspace-write', decision: 'once' },
  },
});

test('an exact in-flight phone confirmation replay keeps one card and does not answer it', async t => {
  const { hub, approvals, replies } = makeFixture(t);
  const initial = request();
  hub._handleHostEventFrame(initial);
  const [first] = approvals();
  assert.equal(first.data.id, 'defined-phone-step-id');
  await wait(12);
  hub._handleHostEventFrame({
    ...initial,
    request: {
      ...initial.request,
      args: { direction: 'down', displayId: 0, target: 'fixture-reading-app' },
    },
  });
  assert.equal(approvals().length, 1, 'the client received a second prompt for the exact same request');
  assert.deepEqual(hub.listPendingInteractions(), [first.data]);
  assert.deepEqual(replies, []);
  assert.equal(hub.sessionAlwaysAllowed.size, 0);
});

test('independent steps, changed scopes and changed host connections still show confirmation', t => {
  const { hub, approvals, replies } = makeFixture(t);
  const first = request();
  hub._handleHostEventFrame(first);
  hub._handleHostEventFrame({ ...first, eventId: 'another-phone-step-id' });
  hub._handleHostEventFrame({
    ...first,
    request: { ...first.request, args: { ...first.request.args, displayId: 12 } },
  });
  hub._handleHostEventFrame({
    ...first,
    request: { ...first.request, authorizationScope: { ...first.request.authorizationScope, decision: 'current-turn' } },
  });
  hub._handleHostEventFrame(request('phone_scroll', 'synthetic-other-chat'));
  hub._handleHostEventFrame(first);
  hub._eventsPeer = { id: 'different-official-peer' };
  hub._handleHostEventFrame(first);
  hub._eventsAbort = new AbortController();
  hub._handleHostEventFrame(first);
  hub._handleHostEventFrame({ ...first, eventId: undefined });
  hub._handleHostEventFrame({ ...first, eventId: undefined });
  assert.equal(approvals().length, 10);
  assert.deepEqual(replies, []);
  for (const id of ['defined-phone-step-id', 'another-phone-step-id']) {
    assert.ok(hub.pendingInteractions.has(id));
  }
});

test('a completed phone confirmation stores no reusable approval or UI tombstone', async t => {
  const { hub, approvals, replies } = makeFixture(t);
  const event = request();
  hub._handleHostEventFrame(event);
  const settled = await hub.respondInteraction(event.eventId, { decision: 'deny' });
  assert.equal(settled.settled, true);
  assert.equal(replies.length, 1);
  assert.deepEqual(replies[0][2], { kind: 'result', value: 'rejected' });
  assert.equal(hub.pendingInteractions.has(event.eventId), false);
  hub._handleHostEventFrame(event);
  assert.equal(approvals().length, 2);
  assert.equal(hub.pendingInteractions.has(event.eventId), true);
  assert.equal(replies.length, 1);
  assert.equal(hub.sessionAlwaysAllowed.size, 0);
});
