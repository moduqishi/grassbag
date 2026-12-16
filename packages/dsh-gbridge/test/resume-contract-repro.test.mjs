import assert from 'node:assert/strict';
import test from 'node:test';
import { SessionNormalizer } from '../lib/normalizer.js';
import { StreamHub } from '../lib/stream-hub.js';

test('mid-attempt opening delivers detached assistant prefix exactly once, then live suffix', () => {
  const hub = new StreamHub({normalizer: new SessionNormalizer()});
  const sent = [];
  hub.publish = (_channel, type, data) => sent.push({type, data});
  const addr = ['session', 'synthetic-session', 'session:synthetic-session'];
  const t = { attemptId: 'synthetic-attempt', turn: 1, step: 0 };
  hub._forwardUpstreamStreamItem(...addr, {type: 'snapshot', header: {id: 'synthetic-session'}, records: [{type: 'turn/start', seq: 0, data: {turn: 1}}, {type: 'step/start', seq: 1, data: {turn: 1, step: 0}}, {type: 'user/message', seq: 2, data: {id: 'u1', role: 'user', content: 'Synthetic prompt'}}], cursor: 2,
    assistantStream: { revision: 2, activeAttempt: {...t, startedAfterSeq: 2, nextIndex: 1,
      stream: [{type: 'text-chunks', index: 0, time0: 1, dt: [], texts: ['prefix ']}]} }});
  hub._forwardUpstreamStreamItem(...addr, {type: 'assistant-stream', frame: {type: 'chunk',
    attemptId: t.attemptId, revision: 3, index: 1, time: 2,
    chunk: {type: 'text-delta', index: 0, text: 'suffix'}}});
  const content = JSON.stringify(sent);
  assert.equal((content.match(/prefix /g) || []).length, 1, content);
  assert.equal((content.match(/suffix/g) || []).length, 1, content);
  assert.ok(content.indexOf('prefix ') < content.indexOf('suffix'));
});

test('joining peer gets current first-step text privately; old replay does not shorten or duplicate it', () => {
  const hub = new StreamHub({normalizer: new SessionNormalizer()});
  const sid = 'synthetic-session', ch = 'session:' + sid;
  const args = ['session', sid, ch];
  const attempt = {attemptId: 'a1', turn: 1, step: 1, startedAfterSeq: 3, nextIndex: 1,
    stream: [{type: 'text-chunks', index: 0, time0: 1, dt: [], texts: ['alpha ']}]};
  const snapshot = {type: 'snapshot', header: {id:sid}, records: [{type: 'turn/start', seq: 0, data: {turn: 1}},
    {type: 'step/start', seq: 1, data: {turn: 1, step: 1}}, {type: 'user/message', seq: 2, data: {id: 'u1', role: 'user', content: 'Synthetic prompt'}}, {type: 'request/context', seq: 3}, {type: 'session/title', seq: 4}],
    cursor: 4, assistantStream: {revision: 2, activeAttempt: attempt}};
  hub.upstreamStreams.set(ch, {subscribers: new Set(['a'])});
  const sentA = [], sentB = [];
  hub.clients.set('a', {id: 'a', welcomed: true, pendingDeltas: new Map(), channels: new Set([ch]), ws: {sendJson: x => sentA.push(x), sendText: x => sentA.push(JSON.parse(x))}});
  hub._forwardUpstreamStreamItem(...args, snapshot);
  const feed = (index, text) => hub._forwardUpstreamStreamItem(...args, {type: 'assistant-stream',
    frame: {type: 'chunk', attemptId: 'a1', revision: index + 2, index, time: index + 1, chunk: {type: 'text-delta', index: 0, text}}});
  feed(1, 'bravo ');
  const preJoin = sentA.length;
  hub.clients.set('b', {id: 'b', welcomed: true, pendingDeltas: new Map(), channels: new Set(), ws: {sendJson: x => sentB.push(x), sendText: x => sentB.push(JSON.parse(x))}});
  hub._subscribeChannel(hub.clients.get('b'), ch);
  assert.equal(sentA.length, preJoin);
  assert.equal(sentB.at(-1).data.turns.at(-1).assistantText, 'alpha bravo ');
  hub._forwardUpstreamStreamItem(...args, snapshot);
  assert.equal(hub.latestSnapshots.get(ch).data.turns.at(-1).assistantText, 'alpha bravo ');
  const seq = hub.seq;
  feed(1, 'bravo ');
  assert.equal(hub.seq, seq);
  feed(2, 'charlie');
  assert.equal(hub.latestSnapshots.get(ch).data.turns.at(-1).assistantText, 'alpha bravo charlie');
});

for (const mode of ['idle', 'turn-start', 'step-start', 'user-context', 'preparing']) test(`first turn opened from ${mode} seeds B without replaying A`, () => {
  const hub = new StreamHub({normalizer: new SessionNormalizer()});
  const sid = 'synthetic-idle', ch = 'session:' + sid, args = ['session', sid, ch];
  const sentA = [], sentB = [];
  const client = (id, sink) => ({id, welcomed: true, pendingDeltas: new Map(),
    channels: new Set(id === 'a' ? [ch] : []),
    ws: {sendJson: x => sink.push(x), sendText: x => sink.push(JSON.parse(x))}});
  hub.clients.set('a', client('a', sentA));
  hub.clients.set('b', client('b', sentB));
  hub.upstreamStreams.set(ch, {subscribers: new Set(['a'])});
  const pipe = item => hub._forwardUpstreamStreamItem(...args, item);
  const raw = [
    {type: 'turn/start', seq: 1, data: {turn: 1}},
    {type: 'step/start', seq: 2, data: {turn: 1, step: 1}},
    {type: 'user/message', seq: 3, data: {id: 'u1', role: 'user', content: 'Synthetic prompt'}},
    {type: 'request/header', seq: 4}, {type: 'request/context', seq: 5},
    {type: 'session/title', seq: 6},
  ];
  const captured = {'idle': 0, 'turn-start': 1, 'step-start': 2, 'user-context': 5, 'preparing': 6}[mode];
  pipe({type: 'snapshot', header: {id:sid}, records: raw.slice(0, captured),
    cursor: captured, assistantStream: {revision: 0}});
  for (const event of raw.slice(captured)) pipe({type: 'event', event});
  pipe({type: 'assistant-stream', frame: {type: 'start', attemptId: 'idle-a1', startedAfterSeq: 5, turn: 1, step: 1, revision: 1}});
  pipe({type: 'assistant-stream', frame: {type: 'chunk', attemptId: 'idle-a1', index: 0, revision: 2, time: 2,
    chunk: {type: 'text-delta', index: 0, text: 'alpha '}}});
  hub._flushClientDeltas(hub.clients.get('a'));
  assert.equal(sentA.at(-1).data.chunk.text, 'alpha ');
  const before = sentA.length;
  hub._subscribeChannel(hub.clients.get('b'), ch);
  assert.equal(sentA.length, before, 'B attachment never replays output to A');
  assert.equal((sentB.at(-1)?.data?.normalizedTurn ?? sentB.at(-1)?.data?.turns?.at(-1))?.assistantText, 'alpha ');
});
