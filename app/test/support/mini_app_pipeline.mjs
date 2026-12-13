// Offline integration fixture: stdout/stdin represent one upgraded socket and
// one result endpoint. No provider, external server, app credentials or files.
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { createRequire } from 'node:module';
import { resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { pathToFileURL } from 'node:url';
import { mountMiniAppTools } from '../../../packages/dsh-gbridge/lib/miniapp-tools.js';
import { StreamHub } from '../../../packages/dsh-gbridge/lib/stream-hub.js';

const fromRoot = createRequire(resolve(process.env.GRASSBAG_DSH_TEST_ROOT, 'package.json'));
const load = name => import(pathToFileURL(fromRoot.resolve('@deepseek-ai/' + name)).href);
const [{ Context }, { SystemPrompt }, { ToolsService }, { ToolExecutionPipeline }, spill] =
    await Promise.all(['cordis', 'dsh-system-prompt', 'dsh-tools', 'dsh-tools/pipeline', 'dsh-spill-policy'].map(load));
const ctx = new Context();
await ctx.plugin(SystemPrompt);
await ctx.plugin(ToolsService);
await ctx.plugin(spill, { maxInlineTokens: 16_384 });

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
socket.close = () => socket.emit('close');
hub.attachClient(socket);
const bridge = mountMiniAppTools(ctx, { hub });
const pipeline = new ToolExecutionPipeline(ctx);
async function invoke(msg) {
  const { exec, kind } = await pipeline.prepare({
    ...(msg.sessionId ? { agent: { session: { id: msg.sessionId, fixturePreset: msg.fixturePreset } } } : {}),
    name: msg.name, callId: 'call-' + msg.id, arguments: msg.args, signal: new AbortController().signal,
  });
  assert.equal(kind, 'dispatch');
  const dispatched = await pipeline.dispatch(exec);
  const final = await pipeline.complete(exec, dispatched);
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
