import test from 'node:test';
import { mountPhoneTools } from '../lib/phone-tools.js';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';

test('app directory reads do not acquire or finish a phone control owner', async (t) => {
  const requests = [];
  const map = new Map();
  const tools = { register(def) { map.set(def.name, def); return () => map.delete(def.name); } };
  let finishSlowRead;
  // Stub only Node's socket IO at its edges. Registration, authorization
  // headers, JSON/HTTP result handling, abort and turn ownership run in gbridge.
  function request(options, receive) {
      assert.equal(options.socketPath, '/tmp/synthetic-phone-catalog.sock');
      assert.equal(options.headers.authorization, 'Bearer synthetic-list-token');
      const req = new EventEmitter();
      let aborted = false;
      req.destroy = (error) => req.emit('error', error);
      options.signal?.addEventListener('abort', () => {
        aborted = true;
        req.destroy(new Error('aborted'));
      }, { once: true });
      req.end = (body) => {
        const payload = JSON.parse(body);
        requests.push({ path: options.path, payload });
        const reply = (result) => queueMicrotask(() => {
          if (aborted) return;
          const res = new EventEmitter();
          res.statusCode = result.blocked ? 403 : 200;
          receive(res);
          res.emit('data', Buffer.from(JSON.stringify(result)));
          res.emit('end');
        });
        if (payload.tool !== 'phone_apps') return reply({ ok: true });
        if (payload.args.query === 'wait') {
          finishSlowRead = () => reply({ ok: true, count: 0, apps: [] });
        } else if (payload.args.query === 'fail') {
          reply({ ok: false, blocked: true, reason: 'synthetic_catalog_unavailable' });
        } else {
          reply({ ok: true, count: 1, apps: [{ name: 'Synthetic', package: 'test.synthetic' }] });
        }
      };
      return req;
  }
  const mounted = mountPhoneTools({ get: (name) => name === 'tools' ? tools : null }, {
    socketPath: '/tmp/synthetic-phone-catalog.sock', token: 'synthetic-list-token', request,
  });
  t.after(() => { mounted.dispose(); });
  const context = (id, signal = undefined) => ({ agent: { session: { id } }, turnId: 'turn-' + id, signal });
  const list = map.get('phone_apps');
  const endRequests = () => requests.filter((r) => r.path === '/v1/turn-end');
  const waitFor = async (predicate) => {
    for (let i = 0; i < 40 && !predicate(); i++) await new Promise((resolve) => setTimeout(resolve, 5));
    assert.ok(predicate());
  };
  const result = await list.execute({ query: 'synthetic' }, context('ordinary'));
  assert.equal(result.count, 1);
  assert.equal(mounted.notifyTurnEnd('ordinary'), false);
  const failed = await list.execute({ query: 'fail' }, context('temporary'));
  assert.equal(failed.ok, false);
  assert.equal(mounted.notifyTurnEnd('temporary', 'error'), false);
  assert.equal(endRequests().length, 0);
  assert.deepEqual(requests.map((r) => [r.path, r.payload.tool]), [
    ['/v1/tool', 'phone_apps'], ['/v1/tool', 'phone_apps'],
  ]);

  mounted.notifyTurnStart('real-control', 'turn-real-control');
  await map.get('phone_tap').execute({ x: 20, y: 35 }, context('real-control'));
  mounted.notifyTurnStart('catalog-only', 'turn-catalog-only');
  const fast = await list.execute({ query: 'synthetic' }, context('catalog-only'));
  assert.equal(fast.ok, true);
  assert.equal(mounted.notifyTurnEnd('catalog-only'), false);
  assert.equal(endRequests().length, 0, 'listing must not finish the real-control owner');

  const ctrl = new AbortController();
  const late = list.execute({ query: 'wait' }, context('cancelled-list', ctrl.signal));
  const lateRejected = assert.rejects(late, /abort|cancel/i);
  await waitFor(() => typeof finishSlowRead === 'function');
  ctrl.abort();
  await lateRejected;
  assert.equal(mounted.notifyTurnEnd('cancelled-list', 'stopped'), false);
  finishSlowRead();
  assert.equal(endRequests().length, 0, 'late/cancelled catalog result must not emit a control turn end');
  assert.equal(mounted.notifyTurnEnd('real-control'), true);
  await waitFor(() => endRequests().length === 1);
  assert.equal(endRequests()[0].payload.sessionId, 'real-control');
});
