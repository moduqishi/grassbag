import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createServer } from 'node:http';
import test from 'node:test';
import { createGbridgeCore, STREAM_PATH } from '../lib/index.js';
import { SessionNormalizer } from '../lib/normalizer.js';
import { StreamHub } from '../lib/stream-hub.js';

const sid = 'multi', channel = 'session:' + sid;
const addr = ['session', sid, channel];
const boundary = step => ({ turn: 1, step });
const start = (step, startedAfterSeq) => ({
  type: 'start', attemptId: 'a' + step, ...boundary(step), startedAfterSeq,
});
const delta = (step, index, text) => ({
  type: 'chunk', attemptId: 'a' + step, index, time: index + 1,
  chunk: { type: 'text-delta', index: 0, text },
});

function history(currentStep) {
  const events = [];
  const push = (type, data) => events.push({ type, data, seq: events.length });
  push('turn/start', { turn: 1 });
  for (let step = 1; step <= currentStep; step++) {
    push('step/start', boundary(step));
    if (step === 1) push('user/message', { id: 'u1', role: 'user', content: 'Question' });
    push('request/context');
    if (step === currentStep) break;
    const id = 'tool' + step;
    push('assistant/message', { ...boundary(step), message: {
      id: 'msg' + step, content: [
        { type: 'text', text: 'working ' + step },
        { type: 'tool-call', name: 'read', id, arguments: {} },
      ],
    } });
    push('tool/result', { callId: id, output: 'ok' });
    push('step/end', boundary(step));
  }
  return events;
}

function opening(step) {
  const events = history(step);
  const cursor = events.at(-1).seq;
  return { type: 'snapshot', header: { id: sid }, cursor,
    records: events.map(event => ({ type: 'event', event })),
    assistantStream: { revision: 7, activeAttempt: {
      ...start(step, cursor), nextIndex: 2,
      stream: [{ type: 'text-chunks', index: 0, time0: 1, dt: [1], texts: ['pre', 'fix'] }],
    } },
  };
}

// A real bridge and TCP sockets, with synthetic session/follow records.
// Wait for pong as an ordered barrier, never use sleeps to infer non-delivery.
test('second-step WS join restores only the missing prefix when normal replay cannot resume', { timeout: 8000 }, async t => {
  const gateway = { has: ep => ep === 'session/follow',
    openStream: async function* (_ep, _args, { signal }) {
      if (!signal.aborted) await once(signal, 'abort');
    } };
  const core = createGbridgeCore({ get: () => undefined }, { gateway });
  const { hub } = core;
  hub.replayCapacity = 4;
  const server = createServer();
  const hostPeer = { id: 'local', principal: { kind: 'owner' }, signal: new AbortController().signal };
  server.on('upgrade', (req, sock, head) => core.handleUpgrade(req, sock, head, { hostPeer }));
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => { core.dispose(); server.close(); });

  const connect = async (resume = {}, target = channel) => {
    const ws = new WebSocket(`ws://127.0.0.1:${server.address().port}${STREAM_PATH}`);
    await once(ws, 'open');
    const frames = [];
    let acknowledge;
    ws.addEventListener('message', ({ data }) => {
      const frame = JSON.parse(data);
      if (frame.op === 'pong') acknowledge();
      else frames.push(frame);
    });
    const drain = () => new Promise(resolve => {
      acknowledge = resolve;
      ws.send(JSON.stringify({ op: 'ping' }));
    });
    ws.send(JSON.stringify({ op: 'hello', v: 1, coalesceMs: 0, channels: [target], ...resume }));
    await drain();
    const welcome = frames.shift();
    assert.equal(welcome.op, 'welcome');
    return { welcome, frames, drain };
  };
  const a = await connect();
  const send = item => hub._forwardUpstreamStreamItem(...addr, item);
  const frame = payload => send({ type: 'assistant-stream', frame: payload });
  const events = history(2);
  for (const event of events) {
    send({ type: 'event', event });
    if (event.seq === 3) {
      frame(start(1, 3));
      frame(delta(1, 0, 'working 1'));
    }
    if (event.type === 'assistant/message') {
      frame({ type: 'end', attemptId: 'a1', index: 1,
        outcome: { kind: 'committed', eventType: event.type, seq: event.seq } });
    }
  }
  frame(start(2, events.at(-1).seq));
  frame(delta(2, 0, 'pre'));
  const cursor = hub.seq;
  frame(delta(2, 1, 'fix'));
  const seq = hub.seq;
  const fresh = await connect();
  const expired = await connect({ lastBootId: hub.bootId, resumeFromSeq: 1 });
  const resumed = await connect({ lastBootId: hub.bootId, resumeFromSeq: cursor });
  const other = await connect({}, 'session:other');
  assert.equal(hub.seq, seq);
  // Drain through the suffix to cover both the private seed and live delivery.
  const suffix = delta(2, 2, 'suffix');
  frame(suffix);
  await Promise.all([a, fresh, expired, resumed, other].map(c => c.drain()));
  assert.equal(other.frames.length, 0);
  assert.equal(resumed.welcome.resumed, true);
  assert.deepEqual(resumed.frames.map(f => f.data.chunk.text), ['fix', 'suffix']);
  assert.deepEqual(a.frames.filter(f => f.data.chunk?.type === 'text-delta').map(f => f.data.chunk.text),
    ['working 1', 'pre', 'fix', 'suffix']);
  for (const c of [fresh, expired]) {
    assert.equal(c.welcome.resumed, false);
    assert.deepEqual(c.frames.map(f => f.data.normalizedTurn?.assistantText ?? f.data.chunk?.text),
      ['prefix', 'suffix']);
    assert.equal(c.frames[0].data.normalizedTurn.turnId, 'turn-1');
    assert.equal(c.frames[0].seq, seq);
  }
});

test('cold follow cut during a later step preserves durable tool history and applies dense deltas once', () => {
  for (const step of [2, 3, 15]) {
    const hub = new StreamHub({ normalizer: new SessionNormalizer() });
    hub.upstreamStreams.set(channel, { subscribers: new Set(), abort: new AbortController() });
    const pipe = item => hub._forwardUpstreamStreamItem(...addr, item);
    const snap = opening(step);
    pipe(snap);
    const tail = () => hub.latestSnapshots.get(channel).data.turns.at(-1);
    assert.equal(tail().assistantText, 'prefix');
    assert.equal(tail().steps.filter(s => s.kind === 'tool').length, step - 1);
    assert.equal(tail().steps[0].text, 'working 1');
    const cursor = hub.seq;
    pipe({ type: 'assistant-stream', frame: delta(step, 1, 'fix') });
    assert.equal(hub.seq, cursor);
    pipe({ type: 'assistant-stream', frame: delta(step, 2, 'suffix') });
    pipe(snap);
    assert.equal(tail().assistantText, 'prefixsuffix');
    pipe({ type: 'assistant-stream', frame: { type: 'end', attemptId: 'a' + step, outcome: {kind: 'abandoned'} } });
    assert.equal(hub.latestSnapshots.has(channel), false);
    hub.dispose();
  }
});

test('do not graft a prefix across a mismatched turn, step, sequence gap, or settlement', () => {
  for (const corrupt of [
    s => { s.header.id = 'other'; },
    s => { s.assistantStream.activeAttempt.nextIndex++; },
    s => { s.assistantStream.activeAttempt.stream[0].texts[0] = 'x'.repeat(128 * 1024); },
    s => { s.assistantStream.activeAttempt.turn++; },
    s => { s.assistantStream.activeAttempt.step--; },
    s => { s.assistantStream.activeAttempt.startedAfterSeq = 3; },
    s => { s.records.splice(3, 1); },
    s => { s.records.find(r => r.event.type === 'step/end').event.data.step++; },
    s => { s.records.at(-1).event.type = 'assistant/message'; },
    s => { s.records.at(-1).event.type = 'assistant/attempt'; },
  ]) {
    const snap = opening(2);
    corrupt(snap);
    const hub = new StreamHub({ normalizer: new SessionNormalizer() });
    hub._forwardUpstreamStreamItem(...addr, snap);
    assert.equal(hub.latestSnapshots.get(channel).data.turns.at(-1).assistantText, '');
    hub.dispose();
  }
});

test('cut before the next attempt seeds a private prefix without copying tool output or previous prose', () => {
  for (const cut of ['earlier-attempt', 'between', 'preparing', 'empty-attempt']) {
    const hub = new StreamHub({ normalizer: new SessionNormalizer() });
    hub.upstreamStreams.set(channel, { subscribers: new Set(), abort: new AbortController() });
    const pipe = item => hub._forwardUpstreamStreamItem(...addr, item);
    const snap = opening(2);
    const events = history(2);
    const end = events.at(-1).seq;
    if (cut === 'earlier-attempt') {
      pipe(opening(1));
      for (const event of events.slice(4)) pipe({ type: 'event', event });
    } else {
      if (cut === 'between') {
        snap.records.splice(-2);
        snap.cursor -= 2;
      }
      if (cut === 'empty-attempt') {
        snap.assistantStream.activeAttempt.nextIndex = 0;
        snap.assistantStream.activeAttempt.stream = [];
      } else {
        delete snap.assistantStream.activeAttempt;
      }
      pipe(snap);
      for (const event of events.slice(snap.cursor + 1)) pipe({ type: 'event', event });
    }
    if (cut !== 'empty-attempt') pipe({ type: 'assistant-stream', frame: start(2, end) });
    pipe({ type: 'assistant-stream', frame: delta(2, 0, 'current') });
    pipe({ type: 'projection', projections: {} }); // Evict the full cached snapshot.
    const received = [];
    hub.clients.set('b', { id: 'b', welcomed: true, pendingDeltas: new Map(),
      channels: new Set(), ws: { sendJson: frame => received.push(frame), close() {} } });
    hub._subscribeChannel(hub.clients.get('b'), channel);
    assert.equal(received.length, 1, cut);
    const turn = received[0].data.normalizedTurn;
    assert.equal(turn.assistantText, 'current', cut);
    assert.equal(turn.userMessage.id, 'u1');
    assert.deepEqual(turn.steps, []);
    assert.equal(turn.assistantMessageId, undefined);
    hub.dispose();
  }
});
