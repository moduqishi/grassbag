import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { mountMiniAppTools } from '../lib/miniapp-tools.js';

function createMockCtx() {
  const registeredTools = new Map();
  const sections = new Map();
  const toolsService = {
    register(spec) {
      if (registeredTools.has(spec.name)) {
        throw new Error(`already registered: ${spec.name}`);
      }
      registeredTools.set(spec.name, spec);
      return () => {
        if (registeredTools.get(spec.name) === spec) {
          registeredTools.delete(spec.name);
        }
      };
    },
  };
  const systemPromptService = {
    getSectionOrder: () => 65,
    section(spec) {
      sections.set(spec.name, spec);
      return () => sections.delete(spec.name);
    },
  };
  const ctx = {
    get(name) {
      if (name === 'tools') return toolsService;
      if (name === 'systemPrompt') return systemPromptService;
      return null;
    },
    inject(deps, cb) {
      if (deps.includes('tools')) cb({ tools: toolsService });
      if (deps.includes('systemPrompt')) cb({ systemPrompt: systemPromptService });
      return () => {};
    },
  };
  return { ctx, registeredTools, sections };
}

test('mountMiniAppTools registers all 6 DSH tools, syncs dynamic SKILL.md & systemPrompt, and routes StreamHub RPC', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-miniapp-tools-'));
  try {
    const { ctx, registeredTools, sections } = createMockCtx();
    const published = [];
    const mockHub = {
      clients: new Map([['c1', { welcomed: true, channels: new Set(['host', 'miniapp:v2']) }]]),
      publish(channel, type, data) {
        published.push({ channel, type, data });
      },
    };

    const state = mountMiniAppTools(ctx, { hub: mockHub, dshHome: tempHome });
    assert.equal(state.active, true);
    assert.equal(state.registered, 10);
    for (const name of [
      'miniapp_list',
      'miniapp_call_skill',
      'miniapp_build',
      'miniapp_test',
      'miniapp_inspect',
      'miniapp_open',
      'miniapp_scaffold',
      'miniapp_validate',
      'miniapp_package',
      'miniapp_preview_push',
    ]) {
      assert.ok(registeredTools.has(name), `expected tool ${name}`);
    }

    // Update catalog -> updates dynamic systemPrompt & writes SKILL.md
    state.updateCatalog({
      apps: [{ id: 'ledger', name: '智能记账本', fileCount: 3, skillCount: 1 }],
      skills: [
        {
          appId: 'ledger',
          appName: '智能记账本',
          id: 'add_expense',
          name: '记一笔账',
          description: '添加支出记录',
          mode: 'headless',
          paramList: [{ name: 'amount', type: 'number', required: true, description: '金额' }],
          examples: ['记一笔午饭 35 元'],
        },
      ],
    });

    const promptText = sections.get('grassbag:miniapp-skills').text();
    assert.match(promptText, /ledger/);
    assert.match(promptText, /add_expense/);
    assert.match(promptText, /miniapp_call_skill/);

    // Allow async skill file write to settle
    await new Promise((r) => setTimeout(r, 40));
    const skillMd = readFileSync(join(tempHome, 'skills', 'grassbag-miniapp-skills', 'SKILL.md'), 'utf8');
    assert.match(skillMd, /name: grassbag-miniapp-skills/);
    assert.match(skillMd, /记一笔账/);

    // Execute miniapp_call_skill tool -> publishes host miniapp.rpc -> resolves cleanly via resolveRpcResult
    const execPromise = registeredTools.get('miniapp_call_skill').execute({
      appId: 'ledger',
      skillId: 'add_expense',
      args: { amount: 35 },
    });

    assert.equal(published.length, 1);
    assert.equal(published[0].channel, 'host');
    assert.equal(published[0].type, 'miniapp.rpc');
    assert.equal(published[0].data.op, 'call_skill');

    const resolved = state.resolveRpcResult(published[0].data.callId, {
      ok: true,
      summary: '已记账 ¥35',
      data: { total: 35 },
    });
    assert.equal(resolved, true);

    const out = await execPromise;
    assert.equal(out.ok, true);
    assert.equal(out.summary, '已记账 ¥35');

    // Hot-reload safety: mounting a second owner on the same registry atomically evicts the prior owner
    const state2 = mountMiniAppTools(ctx, { hub: mockHub, dshHome: tempHome });
    assert.equal(state2.registered, 10);
    assert.equal(state.registered, 0);

    // Offline client fallback for miniapp_list returns cached snapshot
    mockHub.clients.clear();
    state2.updateCatalog({ apps: [{ id: 'cached-app', name: '离线缓存应用' }], skills: [] });
    const offlineList = await registeredTools.get('miniapp_list').execute({});
    assert.equal(offlineList.ok, true);
    assert.equal(offlineList.cached, true);
    assert.equal(offlineList.apps[0].id, 'cached-app');

    state.dispose();
    state2.dispose();
    assert.equal(registeredTools.size, 0);
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
});
