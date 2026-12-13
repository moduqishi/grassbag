import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { createRequire } from 'node:module';
import { resolve, join } from 'node:path';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { pathToFileURL } from 'node:url';
import { createGbridgeCore } from '../lib/index.js';
import { InboxSpliceTracker, movePendingTurnFirst } from '../lib/inbox-queue.js';

const sid = 'queue-order';
const owner = () => ({ id: 'fixture', principal: { kind: 'owner' }, signal: new AbortController().signal });
const msg = (id) => ({
  id, role: 'user', source: { kind: 'user', rpcId: 'request-' + id },
  content: [{ type: 'text', text: 'identical prompts are distinct' }],
});

function makeAgent() {
  const log = [];
  const waiting = ['a','b','c'].map(msg);
  const inbox = {
    nextTurn: waiting, nextStep: [msg('steer')],
    splice(target, start, count, items) {
      assert.equal(target, 'next-turn');
      log.push(items);
      return waiting.splice(start, count, ...items);
    },
  };
  return { session: { id: sid, header: { version: 4 } }, status: 'running', inbox, log };
}

async function bridge(t, agent, snapshot, { peer = owner(), before = () => {}, mode = 'webServer' } = {}) {
  const agents = new Map([[sid, agent]]);
  const calls = [];
  const names = ['session/prompt', 'session/updateQueue', 'session/cancel', 'session/projections'];
  const services = {
    agents,
    typertGateway: {
      claimsEndpoint: ep => names.includes(ep),
      collectSrcClaims: () => names,
      operatorPeer: owner,
      dispatchRpc: async (ep) => {
        calls.push(ep);
        assert.equal(ep, 'session/projections', 'no prompt, cancellation or removal');
        const value = snapshot?.() ?? { values: { inbox: { 'next-turn': [...agent.inbox.nextTurn] } } };
        before(agents);
        return { ok: true, value };
      },
    },
    typert: { local: { list: () => names.map(name => ({ name })) } },
    connection: { admit: () => ({ peer }) },
    webServer: { host: '127.0.0.1', port: 3080 },
  };
  const scratch = mkdtempSync(join(tmpdir(), 'gb-queue-order-'));
  const core = createGbridgeCore({ get: k => services[k], logger: { warn() {} } }, {
    bootId: 'boot-order', dshHome: join(scratch, 'home'), ephemeralRootDir: join(scratch, 'private'),
  });
  const local = mode === 'uds';
  const headers = local ? { authorization: 'Bearer local-fixture' } : {};
  const srv = createServer((req, res) => core.handleHttp(req, res, { mode, bearerToken: local ? 'local-fixture' : undefined }));
  await new Promise(r => srv.listen(0, '127.0.0.1', r));
  t.after(() => {
    core.dispose();
    srv.closeAllConnections?.();
    srv.close();
    rmSync(scratch, { recursive: true, force: true });
  });
  const base = 'http://127.0.0.1:' + srv.address().port + '/gbridge/v1';
  const request = async (itemId, expected, extra = {}, ephemeral = false) => {
    const url = base + '/sessions/' + sid + '/queue/next' + (ephemeral ? '?ephemeral=true' : '');
    const res = await fetch(url, {
      method: 'PATCH', headers: { 'content-type': 'application/json', ...headers },
      body: JSON.stringify({ itemId, expected, bootId: 'boot-order', ...extra }),
    });
    return { status: res.status, body: await res.json() };
  };
  return { request, calls, core, capabilities: async () => (await fetch(base + '/capabilities', { headers })).json() };
}

test('queue-next: one owner-only rotation preserves occurrence IDs, attachments, steering and live turn', async t => {
  const agent = makeAgent();
  const [a,b,c] = agent.inbox.nextTurn;
  b.content.push({ type: 'file', attachment: { attachmentId: 'synthetic' } });
  const { request, calls, capabilities } = await bridge(t, agent);
  assert((await capabilities()).domains.chat.features.includes('queue-next-v1'));
  const first = await request('c', ['a','b','c']);
  assert.equal(first.status, 200, JSON.stringify(first));
  assert.deepEqual(first.body.result, { accepted: true, order: ['c','a','b'] });
  assert.deepEqual(agent.inbox.nextTurn, [c,a,b]);
  assert.equal(agent.inbox.nextTurn[2], b);
  assert.equal(agent.inbox.nextStep[0].id, 'steer');
  assert.equal((await request('c', ['a','b','c'])).status, 409);
  assert.equal(agent.log.length, 1);
  assert.deepEqual(calls, ['session/projections','session/projections']);
});

test('queue-next: local authenticated UDS mode; unsupported web principal does not inherit owner', async t => {
  const agent = makeAgent();
  const web = await bridge(t, agent, null, { peer: null });
  assert(!(await web.capabilities()).domains.chat.features.includes('queue-next-v1'));
  assert.equal((await web.request('b', ['a','b','c'])).status, 403);
  assert.equal(agent.log.length, 0);
  const local = await bridge(t, agent, null, { mode: 'uds' });
  assert((await local.capabilities()).domains.chat.features.includes('queue-next-v1'));
  assert.equal((await local.request('b', ['a','b','c'])).status, 200);
  assert.deepEqual(agent.inbox.nextTurn.map(m => m.id), ['b','a','c']);
  assert.equal(agent.log.length, 1);
});

test('queue-next: owner/boot/lease, changed live queue and expired temporary scope fail closed', async t => {
  const agent = makeAgent();
  const peer = owner();
  let race = false;
  const { request, calls, core, capabilities } = await bridge(t, agent, null, {
    peer, before: () => { if (race) agent.inbox.nextTurn.shift(); },
  });
  const ids = ['a','b','c'];
  peer.principal.kind = 'guest';
  assert(!(await capabilities()).domains.chat.features.includes('queue-next-v1'));
  assert.equal((await request('b', ids)).status, 403);
  peer.principal.kind = 'owner';
  assert.equal((await request('b', ids, { bootId: 'other' })).status, 409);
  assert.equal((await request('b', ids, {}, true)).status, 410);
  assert.equal(calls.length, 0);
  const leases = core.ephemeralSessions;
  const record = leases.registerSession(sid, leases.allocateScratchDir());
  assert.equal((await request('b', ids)).status, 410);
  assert.equal((await request('b', ids, { ephemeralLease: 'wrong' }, true)).status, 410);
  assert.equal((await request('b', ids, { ephemeralLease: record.lease }, true)).status, 200);
  race = true;
  assert.equal((await request('c', ['b','a','c'], { ephemeralLease: record.lease }, true)).status, 409);
  assert.equal(agent.log.length, 1);
  assert.deepEqual(calls, ['session/projections', 'session/projections']);
});

test('queue-next: cannot span another principal, non-user, unsupported, stale or already consumed work', () => {
  for (const alter of [
    a => { a.session.header.origin = 'subagent'; },
    a => { a.status = 'idle'; },
    a => { a.inbox.splice = undefined; },
    a => { a.inbox.nextTurn.push(msg('d')); },
    a => { a.inbox.nextTurn[0].source.kind = 'user-question-reply'; },
    a => { a.inbox.nextTurn[0].source.principal = { kind: 'external' }; },
    a => { a.inbox.nextTurn[0].content[0].text = 'x'.repeat(300000); },
  ]) {
    const agent = makeAgent();
    alter(agent);
    assert.throws(() => movePendingTurnFirst(agent, sid, 'c', ['a','b','c']), { status: 409 });
    assert.equal(agent.log.length, 0);
  }
});

const project = process.env.GRASSBAG_DSH_TEST_ROOT;
test('queue-next: pinned DSH agent loop, durable single splice, retained active turn and claim order', {
  skip: !project && 'Set GRASSBAG_DSH_TEST_ROOT to the project with the pinned DSH',
}, async t => {
  const fromRoot = createRequire(resolve(project, 'package.json'));
  const load = name => import(pathToFileURL(fromRoot.resolve('@deepseek-ai/' + name)).href);
  const [{ Context }, { SystemPrompt }, { ToolsService }, { LlmRuntime, createUserMessage },
    { SessionStore }, { SessionProjectionRegistry }, { AgentRegistry }, { AgentLoop }] = await Promise.all(
    ['cordis','dsh-system-prompt','dsh-tools','dsh-llm','dsh-session','dsh-session-projection',
      'dsh-agent','dsh-agent-loop'].map(load));
  const ctx = new Context();
  const active = Promise.withResolvers();
  const resume = Promise.withResolvers();
  const claims = [];
  try {
    for (const plugin of [SystemPrompt, ToolsService, LlmRuntime, SessionStore,
      SessionProjectionRegistry, AgentRegistry, AgentLoop]) await ctx.plugin(plugin, {});
    await new Promise(r => setImmediate(r));
    ctx.get('tools').setExecutor({
      describe: () => ({ schemas: [], knownNames: [] }),
      execute() { throw new Error('no tools in this test'); },
    });
    const agent = await ctx.get('agentLoop').create(sid, { provider: 'fixture', model: 'offline' });
    agent.ctx.on('agent/inbox/claimed', ({message}) => claims.push(message.source.rpcId), { global: true });
    agent.ctx.on('agent/pre-step', async () => {
      active.resolve();
      await resume.promise;
      return { kind: 'reject' }; // Stop exactly at the boundary, no external model or tools.
    }, { global: true });
    const send = text => agent.followup(createUserMessage(msg(text)));
    send('active');
    await active.promise;
    for (const id of ['a','b','c']) send(id);
    const ids = agent.inbox.nextTurn.map(m => m.id);
    const count = agent.session.snapshotEvents().length;
    const { request, calls } = await bridge(t, agent, () => ctx.get('sessionProjections').snapshot(agent.session));
    const response = await request(ids[2], ids);
    assert.equal(response.status, 200, JSON.stringify(response));
    const events = agent.session.snapshotEvents();
    assert.equal(events.length, count + 1);
    assert.equal(events.at(-1).type, 'agent/inbox/spliced');
    assert.deepEqual(calls, ['session/projections']);
    assert.equal(agent.status, 'running');
    assert.deepEqual(claims, ['request-active']);
    const tracker = new InboxSpliceTracker();
    tracker.resetFromEvents(events);
    assert.deepEqual(tracker.state['next-turn'].map(m => m.id), [ids[2],ids[0],ids[1]]);
    assert.deepEqual(agent.inbox.nextTurn.map(m => m.id), [ids[2],ids[0],ids[1]]);
    resume.resolve();
    await new Promise(r => setImmediate(r));
    // Each deliberately blocked step needs a new, synthetic wake. Check DSH's
    // actual claim order, not just the Flutter presentation of this snapshot.
    for (const wake of ['wake1','wake2','wake3']) {
      send(wake);
      await new Promise(r => setImmediate(r));
    }
    assert.deepEqual(claims, ['request-active','request-c','request-a','request-b']);
  } finally {
    resume.resolve();
    await ctx.fiber.dispose();
  }
});
