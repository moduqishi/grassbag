import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { createGbridgeCore } from '../lib/index.js';
import { SessionNormalizer } from '../lib/normalizer.js';
import { StreamHub } from '../lib/stream-hub.js';
import { InboxSpliceTracker, extractQueueFromInboxProjection } from '../lib/inbox-queue.js';

async function jsonReq(port, path, { method = 'GET', body } = {}) {
  const res = await fetch(`http://127.0.0.1:${port}/gbridge/v1${path}`, {
    method,
    headers: body !== undefined ? { 'content-type': 'application/json' } : {},
    body: body !== undefined ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  return { status: res.status, body: text ? JSON.parse(text) : null };
}

test('inbox-queue reads DSH 0.2.x kebab-case next-step/next-turn and filters non-user injections', () => {
  const queue = extractQueueFromInboxProjection({
    'next-step': [
      {
        id: 'sys-job-1',
        source: { kind: 'background-job' },
        content: [{ type: 'text', text: '[job done]' }],
      },
      {
        id: 'steer-1',
        source: { kind: 'user', rpcId: 'q-rpc-1' },
        content: [{ type: 'text', text: '先改这里' }],
      },
    ],
    'next-turn': [
      {
        id: 'queue-1',
        source: { kind: 'user', rpcId: 'q-rpc-2' },
        content: [
          { type: 'text', text: '顺便看这张图' },
          { type: 'image', attachment: { attachmentId: 'att-1' } },
        ],
      },
      {
        id: 'queue-2',
        source: { kind: 'user', rpcId: 'q-rpc-3' },
        content: [{ type: 'file', attachment: { attachmentId: 'att-2' } }],
      },
    ],
  });

  assert.equal(queue.length, 3);
  assert.deepEqual(queue[0], {
    id: 'steer-1',
    mode: 'steer',
    text: '先改这里',
    hasText: true,
    hasAttachments: false,
    attachmentCount: 0,
    rpcId: 'q-rpc-1',
  });
  assert.deepEqual(queue[1], {
    id: 'queue-1',
    mode: 'queue',
    text: '顺便看这张图',
    hasText: true,
    hasAttachments: true,
    attachmentCount: 1,
    rpcId: 'q-rpc-2',
  });
  assert.deepEqual(queue[2], {
    id: 'queue-2',
    mode: 'queue',
    text: '[附带 1 个附件]',
    hasText: false,
    hasAttachments: true,
    attachmentCount: 1,
    rpcId: 'q-rpc-3',
  });
});

test('SessionNormalizer and StreamHub stay 1:1 identical on mid-turn steer and emit live queue.updated', () => {
  const sid = 's-steer-parity';
  const normalizer = new SessionNormalizer();
  const hub = new StreamHub({ bootId: 'boot-steer', normalizer, logger: { warn: () => {} } });

  const published = [];
  const origPublish = hub.publish.bind(hub);
  hub.publish = (ch, type, data, opts) => {
    published.push({ ch, type, data });
    return origPublish(ch, type, data, opts);
  };

  const steerMsg = {
    id: 'msg-steer-42',
    content: [{ type: 'text', text: '别改测试，只改实现' }],
    source: { kind: 'user', rpcId: 'q-42' },
  };
  const events = [
    { seq: 1, type: 'turn/start', data: { turn: 1 } },
    {
      seq: 2,
      type: 'user/message',
      surfaceOp: 'append',
      data: { id: 'msg-open-1', content: [{ type: 'text', text: '重构全部模块' }], source: { kind: 'user' } },
    },
    { seq: 3, type: 'tool/call', data: { callId: 'c1', name: 'read_file', arguments: { path: 'a.js' } } },
    { seq: 4, type: 'tool/result', data: { callId: 'c1', name: 'read_file', output: 'ok' } },
    {
      seq: 5,
      type: 'agent/inbox/spliced',
      data: { target: 'next-step', start: 0, removedCount: 0, inserted: [steerMsg] },
    },
    {
      seq: 6,
      type: 'agent/inbox/spliced',
      data: { target: 'next-step', start: 0, removedCount: 1, inserted: [], outcome: 'claimed' },
    },
    { seq: 7, type: 'user/message', surfaceOp: 'append', data: steerMsg },
    { seq: 8, type: 'assistant/message', data: { message: { id: 'a2', content: [{ type: 'text', text: '好的，只改实现。' }] } } },
    { seq: 9, type: 'turn/end', data: { turn: 1, reason: { kind: 'completed' } } },
  ];

  // 1. Live StreamHub path (including an interleaved step-2 assistant-stream start frame!)
  for (const ev of events) {
    hub._forwardUpstreamStreamItem('session', sid, `session:${sid}`, { type: 'event', event: ev });
    if (ev.seq === 7) {
      hub._forwardUpstreamStreamItem('session', sid, `session:${sid}`, {
        type: 'assistant-stream',
        frame: { type: 'start', turn: 1, step: 2 },
      });
    }
  }

  const queueFrames = published.filter((f) => f.type === 'queue.updated');
  assert.equal(queueFrames.length, 2);
  assert.equal(queueFrames[0].data.queue.length, 1);
  assert.equal(queueFrames[0].data.queue[0].id, 'msg-steer-42');
  assert.equal(queueFrames[0].data.queue[0].mode, 'steer');
  assert.equal(queueFrames[1].data.queue.length, 0);

  const steerEventFrame = published.find(
    (f) => f.type === 'session.event' && f.data.normalizedTurn?.isSteer === true,
  );
  assert.ok(steerEventFrame, 'expected live session.event for mid-turn steer');
  assert.equal(steerEventFrame.data.normalizedTurn.turnId, 'steer-msg-steer-42');
  assert.equal(steerEventFrame.data.normalizedTurn.status, 'streaming');
  assert.equal(steerEventFrame.data.normalizedTurn.userMessage.text, '别改测试，只改实现');

  // Step-2 assistant-stream start must NOT overwrite steer turnId back to turn-1
  const stepStartDelta = published.find(
    (f) => f.type === 'turn.delta' && f.data.chunk?.type === 'turn/start' && f.data.chunk?.step === 2,
  );
  assert.equal(stepStartDelta?.data.turnId, 'steer-msg-steer-42');

  const completedFrame = published.find((f) => f.type === 'turn.completed');
  assert.equal(completedFrame?.data.turnId, 'steer-msg-steer-42');

  // 2. Batch history normalization must match 1:1!
  const batchTurns = normalizer.normalizeEvents(sid, events);
  assert.equal(batchTurns.length, 2);
  assert.equal(batchTurns[0].turnId, 'turn-1');
  assert.equal(batchTurns[0].isSteer, undefined);
  assert.equal(batchTurns[0].status, 'completed');
  assert.equal(batchTurns[1].turnId, 'steer-msg-steer-42');
  assert.equal(batchTurns[1].isSteer, true);
  assert.equal(batchTurns[1].status, 'completed');
  assert.equal(batchTurns[1].userMessage.text, '别改测试，只改实现');
  assert.equal(batchTurns[1].assistantText, '好的，只改实现。');

  // 3. Idle steer waking a brand-new turn must stay a normal opening turn (not isSteer)
  const idleSteerTurns = normalizer.normalizeEvents('s-idle', [
    {
      seq: 1,
      type: 'agent/inbox/spliced',
      data: { target: 'next-step', start: 0, removedCount: 0, inserted: [steerMsg] },
    },
    { seq: 2, type: 'turn/start', data: { turn: 1 } },
    {
      seq: 3,
      type: 'agent/inbox/spliced',
      data: { target: 'next-step', start: 0, removedCount: 1, inserted: [], outcome: 'claimed' },
    },
    { seq: 4, type: 'user/message', surfaceOp: 'append', data: steerMsg },
    { seq: 5, type: 'turn/end', data: { turn: 1, reason: { kind: 'completed' } } },
  ]);
  assert.equal(idleSteerTurns.length, 1);
  assert.equal(idleSteerTurns[0].turnId, 'turn-1');
  assert.notEqual(idleSteerTurns[0].isSteer, true);

  hub.dispose();
});

test('HTTP chat queue endpoints return authoritative itemId/queue and drain inbox before interrupt & cancel', async (t) => {
  const sid = 's-queue-http';
  const liveInbox = { nextStep: [], nextTurn: [] };
  const dispatched = [];
  let seqId = 0;

  const supported = new Set([
    'session/prompt',
    'session/updateQueue',
    'session/cancel',
    'session/page',
    'session/projections',
  ]);
  const gw = {
    claimsEndpoint: (ep) => supported.has(ep),
    collectSrcClaims: () => [...supported],
    operatorPeer: () => ({ id: 'op' }),
    dispatchRpc: async (ep, payload) => {
      const args = payload?.args ?? {};
      dispatched.push({ ep, args });
      if (ep === 'session/prompt') {
        const req = args.request;
        if (req.requestId === 'not-accepted') return { ok: true, value: { accepted: false } };
        const msg = {
          id: `dsh-msg-${++seqId}`,
          content: req.content,
          source: { kind: 'user', rpcId: req.requestId },
        };
        if (req.mode === 'steer') {
          liveInbox.nextStep.push(msg);
        } else {
          liveInbox.nextTurn.push(msg);
        }
        return { ok: true, value: { accepted: true } };
      }
      if (ep === 'session/updateQueue') {
        const req = args.request;
        const removeFrom = (arr) => {
          const i = arr.findIndex((m) => m.id === req.itemId);
          return i >= 0 ? arr.splice(i, 1)[0] : null;
        };
        if (req.action.kind === 'remove') {
          removeFrom(liveInbox.nextTurn) || removeFrom(liveInbox.nextStep);
        } else if (req.action.kind === 'edit') {
          const m = liveInbox.nextTurn.find((x) => x.id === req.itemId) ||
            liveInbox.nextStep.find((x) => x.id === req.itemId);
          if (m) m.content = req.action.content;
        } else if (req.action.kind === 'steer') {
          const m = removeFrom(liveInbox.nextTurn);
          if (m) liveInbox.nextStep.push(m);
        }
        return { ok: true, value: { accepted: true } };
      }
      if (ep === 'session/cancel') {
        return { ok: true, value: { accepted: true } };
      }
      if (ep === 'session/page') {
        return { ok: true, value: { records: [], hasMore: false } };
      }
      if (ep === 'session/projections') {
        return { ok: true, value: { values: { inbox: { 'next-step': liveInbox.nextStep, 'next-turn': liveInbox.nextTurn } } } };
      }
      return { ok: true, value: {} };
    },
  };

  const agents = new Map([[sid, { inbox: liveInbox }]]);
  const core = createGbridgeCore({
    get: (k) => ({
      agents,
      typertGateway: gw,
      typert: {
        local: {
          list: () => [
            { name: 'session/prompt' },
            { name: 'session/updateQueue' },
            { name: 'session/cancel' },
            { name: 'session/page' },
            { name: 'session/projections' },
          ],
          get: (ep) => (ep === 'session/prompt'
            ? { parameters: [{ wire: 'request', codec: { jsonSchema: { properties: { requestId: {}, content: {} } } } }] }
            : null),
        },
      },
      connection: { admit: () => ({ peer: { id: 'op' } }) },
      webServer: { host: '127.0.0.1', port: 3080 },
    })[k],
    logger: { warn: () => {} },
  }, { bootId: 'boot-queue-http' });

  const srv = createServer((req, res) => core.handleHttp(req, res, { mode: 'webServer' }));
  await new Promise((r) => srv.listen(0, '127.0.0.1', r));
  t.after(() => { core.dispose(); srv.closeAllConnections?.(); srv.close(); });
  const port = srv.address().port;

  // 1. POST /messages (queue) returns real DSH itemId + authoritative queue
  const q1 = await jsonReq(port, `/sessions/${sid}/messages`, {
    method: 'POST',
    body: { text: '第一条排队', mode: 'queue', clientRequestId: 'req-1' },
  });
  assert.equal(q1.status, 200);
  assert.equal(q1.body.itemId, 'dsh-msg-1');
  assert.equal(q1.body.placement, 'queue');
  assert.equal(q1.body.queue.length, 1);

  // 2. PATCH /queue (edit + promote) returns updated queue
  const edited = await jsonReq(port, `/sessions/${sid}/queue`, {
    method: 'PATCH',
    body: { itemId: 'dsh-msg-1', action: 'edit', text: '改后的排队' },
  });
  assert.equal(edited.status, 200);
  assert.equal(edited.body.queue[0].text, '改后的排队');

  const promoted = await jsonReq(port, `/sessions/${sid}/queue`, {
    method: 'PATCH',
    body: { itemId: 'dsh-msg-1', action: 'promote' },
  });
  assert.equal(promoted.status, 200);
  assert.equal(promoted.body.queue[0].mode, 'steer');

  // 3. GET /turns includes live queue
  const turnsRes = await jsonReq(port, `/sessions/${sid}/turns`);
  assert.equal(turnsRes.status, 200);
  assert.equal(turnsRes.body.queue.length, 1);
  assert.equal(turnsRes.body.queue[0].id, 'dsh-msg-1');

  // 4. POST /messages (interrupt) drains pending queue BEFORE session/cancel -> session/prompt
  dispatched.length = 0;
  const intRes = await jsonReq(port, `/sessions/${sid}/messages`, {
    method: 'POST',
    body: { text: '打断改问', mode: 'interrupt', clientRequestId: 'req-int' },
  });
  assert.equal(intRes.status, 200);
  assert.deepEqual(
    dispatched.map((d) => d.ep),
    ['session/updateQueue', 'session/cancel', 'session/prompt'],
  );
  assert.equal(dispatched[0].args.request.action.kind, 'remove');
  assert.equal(dispatched[0].args.request.itemId, 'dsh-msg-1');

  // Plain Stop cancels the current turn only. The waiting ID must survive.
  dispatched.length = 0;
  const stop = await jsonReq(port, `/sessions/${sid}/cancel`, {
    method: 'POST',
    body: {},
  });
  assert.equal(stop.status, 200);
  assert.deepEqual(dispatched.map((d) => d.ep), ['session/cancel']);
  assert.deepEqual(stop.body.queue.map(q => q.id), ['dsh-msg-2']);

  // 5. POST /cancel with clearQueue: true drains inbox BEFORE session/cancel
  dispatched.length = 0;
  const cancelRes = await jsonReq(port, `/sessions/${sid}/cancel`, {
    method: 'POST',
    body: { clearQueue: true },
  });
  assert.equal(cancelRes.status, 200);
  assert.deepEqual(dispatched.map((d) => d.ep), ['session/updateQueue', 'session/cancel']);
  assert.deepEqual(cancelRes.body.queue, []);

  // 6. PATCH /queue action: 'clear' clears multiple items cleanly
  await jsonReq(port, `/sessions/${sid}/messages`, {
    method: 'POST',
    body: { text: 'A', mode: 'queue', clientRequestId: 'req-a' },
  });
  await jsonReq(port, `/sessions/${sid}/messages`, {
    method: 'POST',
    body: { text: 'B', mode: 'steer', clientRequestId: 'req-b' },
  });
  const clearRes = await jsonReq(port, `/sessions/${sid}/queue`, {
    method: 'PATCH',
    body: { action: 'clear' },
  });
  assert.equal(clearRes.status, 200);
  assert.equal(clearRes.body.result.removedCount, 2);
  assert.deepEqual(clearRes.body.queue, []);

  // A retried transport envelope is not a second user action. Explicitly
  // repeated text with another request ID, however, is a distinct send.
  const send = (id, text = '重复内容', mode = 'auto') => jsonReq(port, '/sessions/' + sid + '/messages', {
    method: 'POST', body: { text, mode, clientRequestId: id },
  });
  const prompts = () => dispatched.filter(d => d.ep === 'session/prompt').length;
  dispatched.length = 0;
  assert.equal((await send('once')).status, 200);
  const again = await send('once');
  assert.equal(prompts(), 1, 'replayed ordinary POST must not dispatch twice');
  assert.equal(again.body.duplicate, true);
  assert.equal((await send('once', '不能借用原编号')).status, 409);
  assert.equal(prompts(), 1);
  assert.equal((await send('second')).status, 200);
  assert.equal(prompts(), 2);
  const queued = await send('unique-queue', '待办', 'queue');
  const queuedAgain = await send('unique-queue', '待办', 'queue');
  assert.equal(queuedAgain.body.duplicate, true);
  assert.equal(queuedAgain.body.itemId, queued.body.itemId);
  assert.equal(prompts(), 3);
  const two = await Promise.all([send('race'), send('race')]);
  assert.equal(two.filter(r => r.status === 200 && !r.body.duplicate).length, 1);
  assert.equal(prompts(), 4);
  await send('interrupt-once', '换话题', 'interrupt');
  const callsBeforeReplay = dispatched.length;
  await send('interrupt-once', '换话题', 'interrupt');
  assert.equal(dispatched.length, callsBeforeReplay, 'must not cancel or drain twice');

  // Positive receipts are scoped, opt-in, and never replay a prompt.
  const refused = await send('not-accepted', '拒绝', 'queue');
  assert.equal(refused.body.result.accepted, false);
  await send('steer-receipt', '同文', 'steer');
  const afterSends = prompts();
  const check = 'checkRequestIds=once,once,unknown,second,not-accepted,unique-queue,steer-receipt';
  const history = await jsonReq(port, '/sessions/' + sid + '/turns?' + check);
  assert.equal(history.status, 200);
  assert.deepEqual(history.body.acceptedRequestIds, ['once', 'second', 'unique-queue', 'steer-receipt']);
  const other = await jsonReq(port, '/sessions/another/turns?' + check);
  assert.deepEqual(other.body.acceptedRequestIds, []);
  const ordinary = await jsonReq(port, '/sessions/' + sid + '/turns');
  assert.equal('acceptedRequestIds' in ordinary.body, false);
  assert.equal(prompts(), afterSends);

  // 7. InboxSpliceTracker unit check
  const tracker = new InboxSpliceTracker();
  tracker.applyEvent({
    type: 'agent/inbox/spliced',
    data: { target: 'next-step', start: 0, removedCount: 0, inserted: [{ id: 'm1', content: [{ type: 'text', text: 'hi' }], source: { kind: 'user' } }] },
  });
  assert.equal(tracker.getQueue().length, 1);
  tracker.applyEvent({
    type: 'agent/inbox/spliced',
    data: { target: 'next-step', start: 0, removedCount: 1, inserted: [], outcome: 'claimed' },
  });
  assert.equal(tracker.getQueue().length, 0);
  assert.equal(tracker.consumeClaimedNextStep('m1'), true);
  assert.equal(tracker.consumeClaimedNextStep('m1'), false);
});

test('same server user event replayed across a live handoff is not a new steer; same text with a new id is', () => {
  const normalizer = new SessionNormalizer();
  const hub = new StreamHub({ bootId: 'replay-once', normalizer, logger: { warn() {} } });
  const user = (id, seq) => ({ seq, type: 'user/message', data: {
    id, content: [{ type: 'text', text: '重复内容' }], source: { kind: 'user', rpcId: 'req-' + id } } });
  const history = [
    { seq: 1, type: 'turn/start', data: { turn: 7 } },
    user('u1', 2), user('u1', 2), user('u2', 3), user('u2', 3),
  ];
  const live = [];
  hub.publish = (_, __, data) => { if (data.normalizedTurn?.userMessage) live.push(data.normalizedTurn); };
  try {
    for (const event of history) hub._forwardUpstreamStreamItem('session', 's', 'session:s', { type: 'event', event });
    assert.deepEqual(live.map(t => t.userMessage.id), ['u1', 'u2']);
    assert.equal(live[0].turnId, 'turn-7');
    assert.equal(live[1].turnId, 'steer-u2');
    assert.deepEqual(normalizer.normalizeEvents('s', history).map(t => t.userMessage?.id), ['u1', 'u2']);
  } finally {
    hub.dispose();
  }
});


test('follow cut before user/message keeps the canonical turn without emitting an empty row', () => {
  const normalizer = new SessionNormalizer();
  const hub = new StreamHub({ normalizer });
  const frames = [];
  hub.publish = (_, type, data) => frames.push({ type, data });
  const follow = item => hub._forwardUpstreamStreamItem('session', 's', 'session:s', item);
  const event = (type, seq, data) => ({ type: 'event', event: { type, seq, data } });
  const start = event('turn/start', 1, { turn: 1 });
  const prompt = event('user/message', 5, {
    id: 'm1', role: 'user', content: [{ type: 'text', text: '继续' }],
    source: { kind: 'user', rpcId: 'client-turn-first' },
  });
  const end = event('turn/end', 7, { turn: 1, reason: { kind: 'completed' } });
  try {
    follow(start);
    follow({ type: 'snapshot', records: [start], cursor: 2 });
    assert.deepEqual(frames.at(-1).data.turns, []);
    assert.equal(frames.at(-1).data.openingTurnId, 'turn-1');
    follow(prompt);
    follow(prompt);
    assert.deepEqual(frames.filter(f => f.data.normalizedTurn?.userMessage)
      .map(f => f.data.normalizedTurn.turnId), ['turn-1']);
    follow(end);
    follow({ type: 'snapshot', records: [start, prompt, end], cursor: 8 });
    assert.equal(frames.at(-1).data.openingTurnId, undefined);
    assert.equal(frames.at(-1).data.turns.length, 1);
    const next = event('turn/start', 10, { turn: 2 });
    follow({ type: 'snapshot', records: [start, prompt, end, next], cursor: 11 });
    assert.equal(frames.at(-1).data.openingTurnId, 'turn-2');
    assert.equal(frames.at(-1).data.turns.length, 1);
    follow(event('user/message', 15, { ...prompt.event.data, id: 'm2',
      source: { kind: 'user', rpcId: 'client-turn-second' } }));
    assert.equal(frames.at(-1).data.normalizedTurn.turnId, 'turn-2');
    assert.equal(frames.at(-1).data.normalizedTurn.userMessage.id, 'm2');
  } finally {
    hub.dispose();
  }
});

test('DSH AgentLoop: each identical prompt crosses a mid-open follow cut once', {
  skip: !process.env.GRASSBAG_DSH_TEST_ROOT && 'Set GRASSBAG_DSH_TEST_ROOT to use the offline DSH core',
}, async () => {
  const { offlineDsh } = await import('./dsh-test-context.mjs');
  const { ctx, load } = await offlineDsh(process.env.GRASSBAG_DSH_TEST_ROOT, { agent: true });
  const normalizer = new SessionNormalizer();
  const hub = new StreamHub({ normalizer });
  const sid = 'handoff-once';
  const seen = [], records = [], frames = [];
  try {
    const { createUserMessage } = await load('dsh-llm');
    const agent = await ctx.get('agentLoop').create(sid, { provider: 'fixture', model: 'offline' });
    let completions = 0;
    // No adapters or accounts are configured. Only the model stream is synthetic.
    ctx.llm.stream = async function* () {
      completions++;
      yield { type: 'text-delta', index: 0, text: '好的' };
      yield { type: 'finish', finishReason: 'stop' };
    };
    agent.ctx.on('session/event', (_, event) => seen.push({ type: 'event', event }), { global: true });
    agent.ctx.on('agent/assistant-stream', ({ frame }) => seen.push({ type: 'assistant-stream', frame }),
      { global: true });
    for (const rpcId of ['client-turn-first', 'client-turn-second']) {
      agent.followup(createUserMessage({ role: 'user', source: { kind: 'user', rpcId },
        content: [{ type: 'text', text: '相同内容' }] }));
      await new Promise(resolve => setImmediate(resolve));
    }
    assert.equal(completions, 2);
    hub.publish = (_, type, data) => frames.push({ type, data });
    const follow = item => hub._forwardUpstreamStreamItem('session', sid, 'session:' + sid, item);
    for (const item of seen) {
      if (item.type === 'event') records.push(item);
      follow(item);
      if (item.event?.type === 'turn/start') follow({ type: 'snapshot', records: records.slice() });
    }
    const ids = frames.filter(f => f.data.normalizedTurn?.userMessage)
      .map(f => [f.data.normalizedTurn.turnId, f.data.normalizedTurn.userMessage.id]);
    assert.equal(ids.length, 2);
    assert.notEqual(ids[0][1], ids[1][1]);
    assert.deepEqual(ids, normalizer.normalizeEvents(sid, records).map(t => [t.turnId, t.userMessage.id]));
    for (const [index, rpcId] of ['client-turn-first', 'client-turn-second'].entries()) {
      const staged = frames.find(f => f.type === 'queue.updated' && f.data.queue.some(q => q.rpcId === rpcId));
      assert.equal(staged.data.queue.find(q => q.rpcId === rpcId).id, ids[index][1]);
    }
  } finally {
    hub.dispose();
    await ctx.fiber.dispose();
  }
});
