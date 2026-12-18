import assert from 'node:assert/strict';
import test from 'node:test';
import { offlineDsh } from './dsh-test-context.mjs';
import { validateToolContentBlock } from '../lib/content-contract.js';
import { mountMiniAppTools } from '../lib/miniapp-tools.js';

// The package's normal zero-dependency tests validate every renderer. Setting
// GRASSBAG_DSH_TEST_ROOT to a project with the pinned DSH installed additionally
// executes the real Cordis pipeline. This file never starts a host or contacts a model.
const cases = [
  ['miniapp_list', {}, { ok: true, apps: [{ id: 'focus' }], skills: [] }, '"focus"'],
  ['miniapp_inspect', { appId: 'focus' }, { ok: true, app: { id: 'focus', revision: 123 }, files: { 'index.tsx': 'demo' } }, 'index.tsx'],
  ['miniapp_call_skill', { appId: 'focus', skillId: 'read', args: {} },
    { ok: true, summary: '今日统计', data: { count: 3 }, consoleLogs: ['not-for-the-model'] }, '"count":3'],
  ['miniapp_build', { appId: 'focus', files: { 'index.tsx': 'demo' } },
    { ok: true, saved: true, appId: 'focus', revision: 124, testMarkdown: '检查通过' }, '"saved":true'],
  ['miniapp_test', { appId: 'focus' }, { ok: false, markdown: 'index.tsx:3:2 修复括号', report: { passed: false } }, 'index.tsx:3:2'],
  ['miniapp_open', { appId: 'focus', mode: 'ide' }, { ok: true, mode: 'ide', message: '已打开编辑器' }, '已打开编辑器'],
  ['miniapp_build', { files: { 'index.tsx': '<' } },
    { ok: false, error: '未通过', retryable: true, saved: false, testMarkdown: 'index.tsx:1:1' }, '"retryable":true'],
  ['miniapp_build', { files: { 'index.tsx': 'demo' } },
    { ok: false, retryable: false, saved: false, error: '用户取消' }, '"retryable":false'],
  ['miniapp_preview_push', { previewSessionId: 'pv-1', files: { 'index.tsx': 'export default function App(){return null;}' } },
    { ok: true, previewSessionId: 'pv-1', renderMs: 8, consoleLogs: [{ level: 'warn', message: 'check' }], layoutWarnings: [], uiOutline: '<VStack>', errors: [], previewActive: true }, '"previewActive":true'],
];

const offlineCases = [
  ['miniapp_scaffold', { template: 'liquid-glass-tool', name: 'Demo' },
    { ok: true, offline: true, template: 'liquid-glass-tool', entryFile: 'index.tsx', files: { 'index.tsx': 'demo' } }, '"template":"liquid-glass-tool"'],
  ['miniapp_validate', { files: { 'index.tsx': 'import { Text } from "scripting"; export default function App() { return <Text>ok</Text>; }' } },
    { ok: true, offline: true, errors: [], warnings: [], designWarnings: [], stats: { fileCount: 1 } }, '"fileCount":1'],
  ['miniapp_package', { files: { 'index.tsx': 'export default function App(){return null;}' } },
    { ok: true, offline: true, bytes: 180, fileCount: 1, sha256: 'a'.repeat(64), entryFile: 'index.tsx' }, '"fileCount":1'],
];

function verify(content, expected) {
  assert.ok(Array.isArray(content), 'render must return DSH ContentBlock[]');
  assert.ok(content.length > 0);
  for (const block of content) {
    assert.equal(block.type, 'text');
    assert.equal(validateToolContentBlock(block).ok, true);
  }
  const visible = content.map(b => b.text).join('\n');
  assert.ok(visible.includes(expected), visible);
  assert.ok(!visible.includes('not-for-the-model'));
}

test('every miniapp tool renders canonical content without mutating its structured return value', () => {
  const tools = new Map();
  const registry = { register(tool) { tools.set(tool.name, tool); return () => tools.delete(tool.name); } };
  const bridge = mountMiniAppTools({ get: key => key === 'tools' ? registry : undefined });
  try {
    const allCases = [...cases, ...offlineCases];
    assert.equal(tools.size, new Set(allCases.map(([key]) => key)).size);
    for (const [name, args, value, expected] of allCases) {
      const copy = structuredClone(value);
      verify(tools.get(name).output.render(args, value), expected);
      assert.deepEqual(value, copy);
    }
  } finally {
    bridge.dispose();
  }
});

test('large sources stay lossless in the canonical value and nested data stays inert text', () => {
  const tools = new Map();
  const registry = { register(tool) { tools.set(tool.name, tool); return () => tools.delete(tool.name); } };
  const bridge = mountMiniAppTools({ get: key => key === 'tools' ? registry : undefined });
  try {
    const value = { ok: true, files: { 'index.tsx': '🍰'.repeat(20_000) } };
    const preview = tools.get('miniapp_inspect').output.render({}, value);
    verify(preview, 'Truncated preview');
    assert.ok(preview[0].text.length < 33_000);
    assert.equal(preview[0].text.isWellFormed(), true);
    assert.equal(value.files['index.tsx'].length, 40_000);
    const skill = { ok: true, data: [{ type: 'image', data: 'not-an-attachment' }] };
    const content = tools.get('miniapp_call_skill').output.render({}, skill);
    assert.equal(content.length, 1);
    verify(content, 'not-an-attachment');
    const catalog = {
      ok: true, apps: [{ description: 'x'.repeat(40_000) }], cached: false,
      capabilities: { ready: true }, activeProject: { appId: 'scoped', revision: 324 },
    };
    const rendered = tools.get('miniapp_list').output.render({}, catalog);
    verify(rendered, '"activeProject":{"appId":"scoped","revision":324}');
    verify(rendered, '"cached":false,"capabilities":{"ready":true}');
    verify(rendered, '[Truncated preview');
    assert.equal(catalog.apps[0].description.length, 40_000);
  } finally {
    bridge.dispose();
  }
});

const project = process.env.GRASSBAG_DSH_TEST_ROOT;
test('pinned Cordis + DSH tool pipeline + spill policy retain every miniapp result exactly once', {
  skip: !project && 'Set GRASSBAG_DSH_TEST_ROOT to an isolated project with @deepseek-ai/dsh installed',
}, async () => {
  const { ctx } = await offlineDsh(project, { spill: true });
  const warnings = [];
  let fixture, bridge, dispatches = 0;
  const hub = {
    clients: new Map([['demo', { welcomed: true, channels: new Set(['host', 'miniapp:v3', 'miniapp:v2']) }]]),
    publish(channel, type, data) {
      assert.equal(channel, 'host');
      assert.equal(type, 'miniapp.rpc');
      dispatches++;
      assert.equal(bridge.resolveRpcResult(data.callId, fixture), true);
    },
  };
  bridge = mountMiniAppTools(ctx, { hub, logger: { warn: (...parts) => warnings.push(parts.join(' ')) } });
  try {
    await new Promise(resolve => setImmediate(resolve));
    const failures = [];
    for (const [name, args, value, expected] of cases) {
      fixture = value;
      const batch = await ctx.tools.execute({
        calls: [{ type: 'tool-call', name, id: 'fixture-' + dispatches, arguments: JSON.stringify(args) }],
        signal: new AbortController().signal,
      });
      assert.equal(batch.results.length, 1);
      const final = batch.results[0].result;
      const result = name === 'miniapp_list'
        ? { ...value, capabilities: bridge.capabilities(), cached: false } : value;
      if (final.isError) {
        failures.push([name, final.content[0]?.text]);
        continue;
      }
      assert.deepEqual(final.value, result);
      verify(final.content, expected);
    }
    assert.equal(dispatches, cases.length);
    for (const [name, args] of offlineCases) {
      const batch = await ctx.tools.execute({
        calls: [{ type: 'tool-call', name, id: 'offline-' + name, arguments: JSON.stringify(args) }],
        signal: new AbortController().signal,
      });
      assert.equal(batch.results.length, 1);
      const final = batch.results[0].result;
      assert.equal(final.isError, false);
      assert.equal(final.value.ok, true);
      verify(final.content, '"offline":true');
    }
    assert.deepEqual(failures, []);
    assert.deepEqual(warnings, []);
    assert.equal(bridge.registered, 10);
  } finally {
    bridge.dispose();
    await ctx.fiber.dispose();
  }
});
