import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { Readable } from 'node:stream';
import test from 'node:test';
import { registerChatAndInteractionsDomain } from '../lib/domains/chat.js';
import { StreamHub } from '../lib/stream-hub.js';
import { GbridgeError } from '../lib/http-util.js';

const question = { id: 'topic', question: 'Choose a topic', options: [{ label: 'Books' }] };
const request = { questions: [question], wait: { timed: true, callId: 'call-A' } };
const answers = { answers: [{ id: 'topic', selected: ['Books'] }] };
const body = { sessionId: 'ordinary', callId: 'call-A', answers };
function setup(t, answer) {
  const calls = [];
  const gateway = {
    has: ep => ep === 'userQuestions/answer',
    async call(ep, args, { peer }) {
      calls.push([ep, args, peer]);
      return answer();
    },
    async respondRemoteEvent(...args) { calls.push(['live', ...args]); },
  };
  const hub = new StreamHub({ gateway });
  t.after(() => hub.dispose());
  hub._eventsPeer = { id: 'host' };
  hub._handleHostEventFrame({ type: 'ready', clientId: 'owner' });
  let respond;
  const router = {
    get() {}, put() {}, patch() {}, delete() {},
    post(route, fn) { if (route === '/interactions/:id/respond') respond = fn; },
  };
  registerChatAndInteractionsDomain(router, { ctx: {}, hub, gateway, normalizer: {} });
  function attach(peer) {
    const ws = new EventEmitter();
    const frames = [];
    ws.sendJson = frame => frames.push(frame);
    ws.sendText = text => frames.push(JSON.parse(text));
    ws.close = () => ws.emit('close');
    hub.attachClient(ws, { peer });
    ws.emit('message', JSON.stringify({ op: 'hello', channels: ['host'] }));
    return { ws, frames, pending: frames.find(f => f.op === 'welcome').pendingInteractions };
  }
  async function submit(peer, payload = body) {
    let receipt;
    await respond(Readable.from([Buffer.from(JSON.stringify(payload))]), {
      writeHead(status) { assert.equal(status, 200); },
      end(text) { receipt = JSON.parse(text); },
    }, { params: { id: 'event-A' }, peer });
    return receipt;
  }
  return { hub, calls, attach, submit };
}

test('return and second client see one live question; only one late answer is accepted', async t => {
  let continued = true;
  const { hub, calls, attach, submit } = setup(t, () => {
    if (!continued) return false;
    continued = false;
    return true;
  });
  const a = { id: 'client-a' }, b = { id: 'client-b' };
  const first = attach(a);
  hub._handleHostEventFrame({ type: 'waterfall', event: 'user-questions/request',
    eventId: 'event-A', agentId: body.sessionId, request });
  assert.equal(first.frames.find(f => f.type === 'interaction.requested').data.id, 'event-A');
  first.ws.close();
  for (const client of [attach(a), attach(b)]) {
    assert.deepEqual(client.pending.map(p => [p.id, p.sessionId, p.payload.wait.callId, p.payload.questions[0].id]),
      [['event-A', 'ordinary', 'call-A', 'topic']]);
  }
  hub._handleHostEventFrame({ type: 'cancel', eventId: 'event-A', reason: 'timeout' });
  assert.deepEqual(attach(b).pending, []);
  assert.deepEqual(calls, []);
  assert.deepEqual(await submit(a), { v: 1, id: 'event-A', settled: true, continuedAnswer: true, result: true });
  await assert.rejects(submit(b), e => e.status === 404 && e.code === 'interactions/not_found' && !e.retryable);
  assert.deepEqual(calls, [a, b].map(peer => ['userQuestions/answer',
    { agentId: 'ordinary', callId: 'call-A', answer: answers }, peer]));
});

test('a live response still settles only the original event', async t => {
  const { hub, calls, submit } = setup(t, () => assert.fail('never fall back'));
  hub._handleHostEventFrame({ type: 'waterfall', event: 'user-questions/request',
    eventId: 'event-A', agentId: body.sessionId, request });
  assert.deepEqual(await submit({ id: 'client' }), { v: 1, id: 'event-A', settled: true });
  assert.deepEqual(calls, [['live', 'owner', 'event-A', { kind: 'result', value: answers }, undefined, hub._eventsPeer]]);
});

test('missing or malformed result is not a rejection, receipt, or retry', async t => {
  for (const value of [undefined, null, 'false', 0, { ok: true }]) {
    const { calls, submit } = setup(t, () => value);
    await assert.rejects(submit({ id: 'peer' }), e =>
      e.status === 502 && e.code === 'interactions/unconfirmed' && !e.retryable);
    assert.equal(calls.length, 1);
  }
});

test('an upstream failure is not a rejection and is not replayed', async t => {
  const failure = new GbridgeError(503, 'gbridge/gateway_unavailable', 'synthetic network failure');
  const { calls, submit } = setup(t, () => { throw failure; });
  await assert.rejects(submit({ id: 'peer' }), e => e === failure);
  assert.equal(calls.length, 1);
});
