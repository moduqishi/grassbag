import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { resolve } from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';
import { mountTodoGuidance } from '../lib/todo-guidance.js';

const schema = { type: 'object', required: ['todos'], properties: {
  todos: { type: 'array', items: { type: 'object', required: ['content', 'status'],
    properties: { content: { type: 'string' }, status: { type: 'string', enum: ['pending', 'in_progress', 'completed'] } } } },
} };
const item = { content: '核对合成结果', status: 'in_progress' };
const problem = 'Error: invalid arguments: "todos" must be an array';

test('guidance is scoped, opt-in by schema, policy-preserving and inactive after disposal', async () => {
  let prompt, post, off = 0;
  const tool = { parameters: structuredClone(schema) };
  const scope = {};
  const release = () => off++;
  const dispose = mountTodoGuidance({
    inject: (_, cb) => {
      cb({
        tools: { get: (name, s) => name === 'todo_write' && s === scope ? tool : undefined },
        systemPrompt: { section: def => { prompt = def.text; return release; } },
        on: (topic, callback) => { assert.equal(topic, 'tools/post-execute'); post = callback; return release; },
      });
      return release;
    },
  });
  assert.equal(prompt({ scope: {} }), '');
  assert.match(prompt({ scope }), /"todos":\[\{/);
  const exec = { name: 'todo_write', agent: scope };
  const bad = { isError: true, content: [{ type: 'text', text: problem }], error: { info: { code: 'INVALID_ARGS' } } };
  const ok = { kind: 'accept', additionalContexts: [{ content: 'preserve' }] };
  const deny = { kind: 'block', feedback: [] };
  const redaction = { kind: 'accept', content: [] };
  const invoke = (x = exec, r = bad, answer = ok) => post(x, r, async () => answer);
  const corrected = await invoke();
  assert.equal(corrected.additionalContexts, ok.additionalContexts);
  assert.ok(corrected.content[0].text.startsWith(problem + '\n'));
  assert.equal(bad.content[0].text, problem);
  for (const decision of [deny, redaction, { kind: 'accept', value: null }]) {
    assert.equal(await invoke(exec, bad, decision), decision);
  }
  for (const x of [{ ...exec, name: 'other' }, { ...exec, agent: {} }, { ...exec, signal: AbortSignal.abort() }]) {
    assert.equal(await invoke(x), ok);
  }
  for (const r of [{ ...bad, isError: false }, { ...bad, error: {} }, { ...bad, content: [] },
    { ...bad, content: [{ type: 'text', text: 'different failure' }] }]) {
    assert.equal(await invoke(exec, r), ok);
  }
  tool.parameters.properties.todos.items.required.push('key');
  assert.equal(await invoke(), ok);
  assert.equal(prompt({ scope }), '');
  tool.parameters = schema;
  dispose();
  dispose();
  assert.equal(off, 3);
  assert.equal(await invoke(), ok);
  assert.equal(prompt({ scope }), '');
  mountTodoGuidance({})();
});

const project = process.env.GRASSBAG_DSH_TEST_ROOT;
test('real DSH todo_write: reject non-arrays with one correction, never replay or erase', {
  skip: !project && 'Set GRASSBAG_DSH_TEST_ROOT to an isolated DSH installation',
}, async t => {
  const fromRoot = createRequire(resolve(project, 'package.json'));
  const load = name => import(pathToFileURL(fromRoot.resolve('@deepseek-ai/' + name)).href);
  const [{ Context }, { SystemPrompt }, { ToolsService }, { SessionProjectionRegistry }, todo] =
    await Promise.all(['cordis', 'dsh-system-prompt', 'dsh-tools', 'dsh-session-projection', 'dsh-tool-todo'].map(load));
  const ctx = new Context();
  t.after(() => ctx.fiber.dispose());
  if (SessionProjectionRegistry.inject?.includes('sessionData')) {
    const { SessionDataService } = await load('dsh-session-data');
    // No session storage: this fixture uses only transient projection registrations.
    await ctx.plugin(class Volatile extends SessionDataService {
      open() { throw Error('No storage'); }
      create() { throw Error('No storage'); }
    });
  }
  await ctx.plugin(SessionProjectionRegistry);
  await ctx.plugin(SystemPrompt);
  await ctx.plugin(ToolsService);
  const native = await load(typeof ctx.tools.setRoot === 'function' ? 'dsh-tool-registry-native' : 'dsh-tool-executor-native');
  await ctx.plugin(native);
  await ctx.plugin(todo, { allowParallelInProgress: false });
  const dispose = mountTodoGuidance(ctx);
  await new Promise(resolve => setImmediate(resolve));
  const writes = [];
  const agent = { session: { id: 'fixture', append(type, value) { writes.push([type, value]); } } };
  const prompt = await ctx.systemPrompt.assemble({ scope: agent });
  const section = prompt.sections.find(s => s.name === 'grassbag:todo-array');
  assert.match(section.text, /"todos":\[\{/);
  let sequence = 0;
  async function invoke(args) {
    const batch = await ctx.tools.execute({ calls: [{ type: 'tool-call', name: 'todo_write', id: 'check-' + ++sequence,
      arguments: JSON.stringify(args) }], agent, signal: new AbortController().signal });
    assert.equal(batch.results.length, 1);
    return batch.results[0].result;
  }
  const old = { content: '合成步骤一', status: 'completed' };
  const list = [old, item];
  assert.equal((await invoke({ todos: list })).isError, false);
  assert.deepEqual(writes, [['todo/write', { todos: list }]]);
  for (const value of [JSON.stringify(list), { todos: list }, item, '', '[]', null, 'broken', undefined]) {
    const result = await invoke({ todos: value });
    assert.equal(result.isError, true);
    assert.equal(result.error.info.code, 'INVALID_ARGS');
    const text = result.content[0].text;
    assert.ok(text.startsWith(value === undefined ? 'Error: invalid arguments: missing required property "todos"' : problem));
    assert.match(text, /未更新。.*"todos":\[\{/);
    assert.ok(!text.includes(item.content));
    assert.equal(writes.length, 1);
  }
  const malformed = await invoke({ todos: [{ content: 'x' }] });
  assert.equal(malformed.isError, true);
  assert.doesNotMatch(malformed.content[0].text, /未更新。/);
  assert.equal(writes.length, 1);
  // A new, corrected call from the scripted model keeps all other tasks,
  // whereas a genuine [] remains the core's explicit whole-list reset.
  const repaired = [old, { ...item, status: 'completed' }];
  assert.equal((await invoke({ todos: repaired })).isError, false);
  assert.deepEqual(writes[1], ['todo/write', { todos: repaired }]);
  assert.equal((await invoke({ todos: [] })).isError, false);
  assert.deepEqual(writes[2], ['todo/write', { todos: [] }]);
  dispose();
  const baseline = await invoke({ todos: JSON.stringify(list) });
  assert.equal(baseline.content[0].text, problem);
  assert.equal(writes.length, 3);
});
