import assert from 'node:assert/strict';
import test from 'node:test';
import { setTimeout as wait } from 'node:timers/promises';
import { StreamHub } from '../lib/stream-hub.js';

async function eventually(check) {
  for (let i = 0; i < 100; i++) {
    if (check()) return;
    await wait(2);
  }
  assert.fail('the fixture stream did not reach the expected state');
}

for (const reuseClientId of [false, true]) {
  test('a retired DSH $events stream never clears a live question (reused id=' + reuseClientId + ')', async () => {
    const oldEnd = Promise.withResolvers(), oldClosed = Promise.withResolvers();
    const newEnd = Promise.withResolvers();
    const peer = { id: 'test-owner' };
    const results = [];
    const closures = [];
    let launches = 0;
    const gateway = {
      ready: true,
      resolvePeer: () => peer,
      has: () => false,
      respondRemoteEvent: async (...args) => { results.push(args); },
      openRemoteEvents() {
        const old = ++launches === 1;
        return (async function* () {
          try {
            yield { type: 'ready', clientId: old || reuseClientId ? 'first-client' : 'new-client' };
            yield {
              type: 'waterfall',
              event: 'user-questions/request',
              eventId: old ? 'old-question' : 'new-question',
              request: { questions: [{ id: 'course-choice', question: 'Choose a practice topic' }] },
            };
            await (old ? oldEnd.promise : newEnd.promise);
          } finally {
            if (old) oldClosed.resolve();
          }
        })();
      },
    };
    const hub = new StreamHub({ gateway });
    const publish = hub.publish.bind(hub);
    hub.publish = (channel, type, data) => {
      if (channel === 'host' && type === 'interaction.resolved') closures.push(data);
      return publish(channel, type, data);
    };
    try {
      hub.startHostEventPump();
      await eventually(() => hub.pendingInteractions.has('old-question'));
      const oldPump = hub._eventsAbort;
      hub.restartHostEventPump();
      await eventually(() => hub.pendingInteractions.has('new-question'));
      const activePump = hub._eventsAbort;
      const healthyTimer = hub._eventsHealthyTimer;
      assert.notEqual(activePump, oldPump);
      assert.ok(healthyTimer);

      // Reproduce late completion after the real replacement logic has already
      // delivered a question through the new upstream connection.
      oldEnd.resolve();
      await oldClosed.promise;
      await eventually(() => !hub.pendingInteractions.has('old-question'));
      assert.deepEqual(hub.listPendingInteractions().map(item => item.id), ['new-question']);
      assert.equal(hub._eventsAbort, activePump);
      assert.equal(hub._eventsHealthyTimer, healthyTimer);
      assert.deepEqual(closures.map(({ id, reason }) => [id, reason]), [['old-question', 'host_disconnected']]);
      assert.deepEqual(results, [], 'reconnection does not answer user questions');
      assert.equal(launches, 2, 'the retired pump must not schedule a third stream');
    } finally {
      hub.dispose();
      oldEnd.resolve();
      newEnd.resolve();
    }
  });
}
