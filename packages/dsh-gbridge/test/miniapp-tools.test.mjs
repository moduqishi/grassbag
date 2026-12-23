import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { mountMiniAppTools } from '../lib/miniapp-tools.js';

function createMockCtx({ permissionPresets = null, config = null } = {}) {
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
    ...(config ? { config } : {}),
    get(name) {
      if (name === 'tools') return toolsService;
      if (name === 'systemPrompt') return systemPromptService;
      if (name === 'permissionPresets') return permissionPresets;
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

    // Wait deterministically for async atomic SKILL.md write to settle under heavy concurrency
    const skillMdPath = join(tempHome, 'skills', 'grassbag-miniapp-skills', 'SKILL.md');
    const deadline = Date.now() + 3000;
    let skillMd = '';
    while (Date.now() < deadline) {
      try {
        const content = readFileSync(skillMdPath, 'utf8');
        if (content.includes('记一笔账')) {
          skillMd = content;
          break;
        }
      } catch (err) {
        if (err?.code !== 'ENOENT') throw err;
      }
      await new Promise((r) => setTimeout(r, 15));
    }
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

test('miniapp_package blocks disk write in read-only session while allowing base64 output without outputPath', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-miniapp-ro-home-'));
  const workDir = mkdtempSync(join(tmpdir(), 'gb-miniapp-ro-work-'));
  try {
    const roSession = { id: 'sess-readonly-1' };
    const { ctx, registeredTools } = createMockCtx({
      permissionPresets: {
        current(session) {
          return session === roSession ? 'read-only' : 'workspace-write';
        },
      },
    });
    const mockHub = { clients: new Map(), publish() {} };
    const state = mountMiniAppTools(ctx, { hub: mockHub, dshHome: tempHome, workspaceRoot: workDir });
    const pkgTool = registeredTools.get('miniapp_package');
    const files = { 'index.tsx': 'export default function App() { return null; }' };

    // Read-only session with outputPath -> blocked with READ_ONLY_SESSION and nothing written to disk
    const blocked = await pkgTool.execute(
      { files, outputPath: 'dist/ro-blocked.scripting' },
      { agent: { session: roSession, cwd: workDir } },
    );
    assert.deepEqual(blocked, {
      ok: false,
      offline: true,
      code: 'READ_ONLY_SESSION',
      retryable: false,
      error: '当前会话为只读模式，禁止将小程序打包文件写入磁盘（可省略 outputPath 仅返回 base64）。',
    });
    assert.equal(existsSync(join(workDir, 'dist', 'ro-blocked.scripting')), false);

    // Also blocks when session is passed directly on execCtx.session
    const blockedDirect = await pkgTool.execute(
      { files, outputPath: 'dist/ro-blocked-2.scripting' },
      { session: roSession, cwd: workDir },
    );
    assert.equal(blockedDirect.ok, false);
    assert.equal(blockedDirect.code, 'READ_ONLY_SESSION');
    assert.equal(blockedDirect.retryable, false);
    assert.equal(existsSync(join(workDir, 'dist', 'ro-blocked-2.scripting')), false);

    // Read-only session without outputPath -> allowed, returns base64
    const allowedMem = await pkgTool.execute(
      { files },
      { agent: { session: roSession, cwd: workDir } },
    );
    assert.equal(allowedMem.ok, true);
    assert.equal(allowedMem.offline, true);
    assert.equal(allowedMem.outputPath, undefined);
    assert.equal(typeof allowedMem.base64, 'string');
    assert.ok(allowedMem.base64.length > 0);
    assert.ok(allowedMem.bytes > 0);

    state.dispose();
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('miniapp_package rejects disk write with NO_WORKSPACE_ROOT when no workspace root is configured (no process.cwd fallback)', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-miniapp-nowork-home-'));
  try {
    const { ctx, registeredTools } = createMockCtx();
    const mockHub = { clients: new Map(), publish() {} };
    const state = mountMiniAppTools(ctx, { hub: mockHub, dshHome: tempHome });
    const pkgTool = registeredTools.get('miniapp_package');
    const files = { 'index.tsx': 'export default function App() { return null; }' };
    const probeRelPath = `.miniapp-no-workspace-root-probe-${process.pid}.scripting`;
    const probeInCwd = join(process.cwd(), probeRelPath);

    const rejected = await pkgTool.execute({ files, outputPath: probeRelPath }, {});
    assert.equal(rejected.ok, false);
    assert.equal(rejected.offline, true);
    assert.equal(rejected.code, 'NO_WORKSPACE_ROOT');
    assert.equal(rejected.retryable, false);
    assert.equal(typeof rejected.error, 'string');
    assert.ok(rejected.error.length > 0);
    assert.equal(existsSync(probeInCwd), false, 'must not silently fall back to process.cwd()');

    // Without outputPath, packaging to base64 still succeeds without workspaceRoot
    const memOk = await pkgTool.execute({ files }, {});
    assert.equal(memOk.ok, true);
    assert.equal(memOk.offline, true);
    assert.equal(typeof memOk.base64, 'string');
    assert.ok(memOk.base64.length > 0);

    state.dispose();
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
});

test('miniapp_package writes outputPath into active ephemeral scratch workDir instead of persistent workspaceRoot', async () => {
  const tempHome = mkdtempSync(join(tmpdir(), 'gb-miniapp-ephem-home-'));
  const persistentRoot = mkdtempSync(join(tmpdir(), 'gb-miniapp-persist-ws-'));
  const ephemWorkDir = mkdtempSync(join(tmpdir(), 'gb-miniapp-ephem-wd-'));
  try {
    const { ctx, registeredTools } = createMockCtx();
    let expired = false;
    const mockHub = {
      clients: new Map(),
      publish() {},
      ephemeralSessions: {
        isClosedOrDeletedSession: () => false,
        isEphemeralSession: (sid) => sid === 'ephem-mini-1',
        ensureWorkDir: (sid) =>
          sid === 'ephem-mini-1'
            ? (expired
                ? { ok: false, expired: true, recreated: false, workDir: '' }
                : { ok: true, expired: false, recreated: false, workDir: ephemWorkDir })
            : { ok: true, expired: false, recreated: false, workDir: '' },
        resolveActiveSessionRecord: (sid) =>
          sid === 'ephem-mini-1' && !expired ? { sessionId: sid, workDir: ephemWorkDir } : null,
      },
    };
    const state = mountMiniAppTools(ctx, { hub: mockHub, dshHome: tempHome, workspaceRoot: persistentRoot });
    const pkgTool = registeredTools.get('miniapp_package');
    const files = { 'index.tsx': 'export default function App() { return null; }' };

    const okRes = await pkgTool.execute(
      { files, outputPath: 'dist/temp-app.scripting' },
      { agent: { session: { id: 'ephem-mini-1', header: { cwd: ephemWorkDir } }, cwd: ephemWorkDir } },
    );
    assert.equal(okRes.ok, true);
    assert.equal(okRes.outputPath, 'dist/temp-app.scripting');
    assert.equal(existsSync(join(ephemWorkDir, 'dist', 'temp-app.scripting')), true, 'must write into ephemeral scratch dir');
    assert.equal(existsSync(join(persistentRoot, 'dist', 'temp-app.scripting')), false, 'must NEVER leak into persistent workspaceRoot');

    // Once expired, must reject with EPHEMERAL_EXPIRED instead of falling back to persistentRoot
    expired = true;
    const expiredRes = await pkgTool.execute(
      { files, outputPath: 'dist/after-exit.scripting' },
      { agent: { session: { id: 'ephem-mini-1', header: { cwd: ephemWorkDir } }, cwd: ephemWorkDir } },
    );
    assert.equal(expiredRes.ok, false);
    assert.equal(expiredRes.code, 'EPHEMERAL_EXPIRED');
    assert.equal(existsSync(join(persistentRoot, 'dist', 'after-exit.scripting')), false);

    state.dispose();
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
    rmSync(persistentRoot, { recursive: true, force: true });
    rmSync(ephemWorkDir, { recursive: true, force: true });
  }
});
