// Offline integration fixture: stdout/stdin represent one upgraded socket and
// one result endpoint. No provider, external server, app credentials or files.
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { createInterface } from 'node:readline';
import { offlineDsh } from '../../../packages/dsh-gbridge/test/dsh-test-context.mjs';
import { mountMiniAppTools } from '../../../packages/dsh-gbridge/lib/miniapp-tools.js';
import { StreamHub } from '../../../packages/dsh-gbridge/lib/stream-hub.js';

const { ctx } = await offlineDsh(process.env.GRASSBAG_DSH_TEST_ROOT, { spill: true });

// Only the host session service can attest an effective preset. This
// synthetic projection is separate from the tool's model-controlled args.
ctx.provide('permissionPresets', {
  current: session => session.fixturePreset,
  resolve: preset => ({ sandbox: preset, approval: preset === 'danger-full-access' ? 'never' : 'ask' }),
});

const line = obj => process.stdout.write(JSON.stringify(obj) + '\n');
const hub = new StreamHub({ bootId: 'studio' });
const socket = new EventEmitter();
socket.sendJson = frame => line({ frame });
socket.sendText = text => socket.sendJson(JSON.parse(text));
socket.closed = false;
socket.close = () => {
  if (socket.closed) return;
  socket.closed = true;
  socket.emit('close');
};
socket.terminate = socket.close;
// The JSON pipe carries application frames only. A live WebSocket peer would
// answer the hub's control-frame ping with a pong, including during long tests.
socket.ping = () => {
  if (socket.closed) return false;
  queueMicrotask(() => {
    if (!socket.closed) socket.emit('pong');
  });
  return true;
};
hub.attachClient(socket);
const bridge = mountMiniAppTools(ctx, { hub });
async function invoke(msg) {
  const batch = await ctx.tools.execute({
    ...(msg.sessionId ? { agent: { session: { id: msg.sessionId, fixturePreset: msg.fixturePreset } } } : {}),
    calls: [{ type: 'tool-call', name: msg.name, id: 'call-' + msg.id, arguments: JSON.stringify(msg.args ?? {}) }],
    signal: new AbortController().signal,
  });
  assert.equal(batch.results.length, 1);
  const final = batch.results[0].result;
  assert.ok(!final.isError, JSON.stringify(final.content));
  assert.ok(Array.isArray(final.content) && final.content[0].type === 'text');
  line({ id: msg.id, response: final.value, visible: final.content[0].text });
}
for await (const raw of createInterface({ input: process.stdin })) {
  const msg = JSON.parse(raw);
  if (msg.frame) socket.emit('message', JSON.stringify(msg.frame));
  if (msg.result) assert.equal(bridge.resolveRpcResult(msg.result.callId, msg.result.result), true);
  if (msg.catalog) line({ id: msg.id, response: { ok: true, capabilities: bridge.capabilities() } });
  if (msg.name) void invoke(msg);
}
bridge.dispose();
hub.dispose();
await ctx.fiber.dispose();
