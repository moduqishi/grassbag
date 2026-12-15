// SPDX-FileCopyrightText: 2026 moduqishi
// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { createRequire, registerHooks } from 'node:module';
import { readFile } from 'node:fs/promises';
import { join, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';
import { offlineDsh } from './public-dsh-context.mjs';

// This is the same Cordis/AgentLoop contract as the repository's DSH test
// context. The only provider is a synthetic stream; no host profile is loaded.
export async function exerciseCore(project, pin) {
  const fromProject = createRequire(join(project, 'package.json'));
  const base = join(project, 'node_modules') + sep;
  const meta = JSON.parse(await readFile(join(base, '@deepseek-ai/dsh/package.json'), 'utf8'));
  assert.equal(meta.name, '@deepseek-ai/dsh');
  assert.equal(meta.version, pin.dsh);
  assert.equal(meta.engines.node, pin.nodeRange);
  assert.ok(fromProject('semver').satisfies(process.version, meta.engines.node), 'incompatible Node');
  const modules = new Set(['semver']);
  const listener = registerHooks({
    resolve(specifier, context, next) {
      const result = next(specifier, context);
      if (!result.url.startsWith('node:')) {
        const file = fileURLToPath(result.url);
        assert.ok(file.startsWith(base) && !file.endsWith('.node'), 'unexpected external dependency');
        const name = file.slice(base.length).split(sep);
        modules.add(name.slice(0, name[0].startsWith('@') ? 2 : 1).join('/'));
      }
      return result;
    },
  });
  let ctx;
  try {
    const loaded = await offlineDsh(project, {agent: true});
    ctx = loaded.ctx;
    const { createUserMessage } = await loaded.load('dsh-llm');
    const agent = await ctx.get('agentLoop').create('ios-fixture', { provider: 'fixture', model: 'offline' });
    const frames = [];
    const markers = ['GrassBag-草稿-1', 'GrassBag-回复-2'];
    let calls = 0;
    agent.ctx.on('agent/assistant-stream', ({ frame }) => {
      if (frame.type === 'chunk' && frame.chunk.type === 'text-delta') frames.push(frame.chunk.text);
    }, {global: true});
    ctx.llm.stream = async function* () {
      assert.ok(calls < markers.length);
      const marker = markers[calls++];
      yield { type: 'text-delta', index: 0, text: marker.slice(0, 9) };
      yield { type: 'text-delta', index: 0, text: marker.slice(9) };
      yield { type: 'finish', finishReason: 'stop' };
    };
    let types;
    for (const [i, expected] of markers.entries()) {
      const before = agent.session.snapshotEvents().length;
      const start = Date.now();
      agent.followup(createUserMessage({
        role: 'user', source: {kind: 'user', rpcId: 'qa-' + i},
        content: [{type: 'text', text: '合成输入 ' + i}],
      }));
      let events;
      do {
        await delay(15);
        events = agent.session.snapshotEvents().slice(before);
        types = events.map(event => event.type);
        if (types.includes('turn/end') && agent.status === 'idle') break;
      } while (Date.now() - start < 8000);
      assert.equal(agent.status, 'idle');
      assert.equal(calls, i + 1);
      for (const type of ['turn/start', 'user/message', 'assistant/message', 'turn/end']) {
        assert.equal(types.filter(v => v === type).length, 1, type);
      }
      assert.ok(JSON.stringify(events.find(v => v.type === 'assistant/message')).includes(expected));
      assert.equal(frames.slice(i * 2).join(''), expected);
    }
    assert.deepEqual([...modules].sort(), pin.packages.filter(name => name !== '@deepseek-ai/dsh'));
    return { dsh: meta.version, range: meta.engines.node, calls, textFrames: frames.length,
      completedTurns: agent.session.snapshotEvents().filter(e => e.type === 'turn/end').length,
      status: agent.status, modules: modules.size };
  } finally {
    await ctx?.fiber.dispose();
    listener.deregister();
  }
}
