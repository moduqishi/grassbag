/**
 * Regression & contract suite for:
 *  1. Cordis `tools` hot-reload & overlapping `gbridge` remount (the exact `UNKNOWN_TOOL` race
 *     observed when `cordis.patch.yml` reloads right after session header capture).
 *  2. Codex-inspired `phone_batch`, `phone_scroll`, `phone_virtual_display` tools, compact AX
 *     tree rendering, and `systemPrompt` guidance injection.
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { mountPhoneTools, renderPhoneToolOutput } from '../lib/phone-tools.js';
import { summarizeTool } from '../lib/normalizer.js';

function createStrictToolsRegistry() {
  const map = new Map();
  const layers = { tools: map };
  return {
    layers,
    map,
    register(def) {
      if (map.has(def.name)) {
        throw new Error(`tool "${def.name}" is already registered`);
      }
      map.set(def.name, def);
      return () => {
        if (map.get(def.name) === def) {
          map.delete(def.name);
        }
      };
    },
  };
}

test('Cordis tools service replacement & overlapping gbridge hot-reload never drop phone_* tools (UNKNOWN_TOOL fix)', () => {
  const socketPath = '/tmp/nonexistent-gb-reload-test.sock';
  const token = 'reload-tok';

  // Simulate Cordis reactive `inject(['tools'], ...)` + `ctx.get('tools')`
  let currentTools = createStrictToolsRegistry();
  const toolInjectListeners = new Set();
  const makeCtx = () => {
    const cleanups = [];
    return {
      get: (k) => (k === 'tools' ? currentTools : null),
      on: () => () => {},
      inject: (deps, cb) => {
        if (!Array.isArray(deps) || !deps.includes('tools')) return () => {};
        let scopeDisposers = [];
        const invoke = () => {
          for (const d of scopeDisposers.splice(0)) d();
          const toolCtx = {
            tools: currentTools,
            get: (k) => (k === 'tools' ? currentTools : null),
            effect: (fn) => {
              const off = fn();
              if (typeof off === 'function') scopeDisposers.push(off);
            },
          };
          cb(toolCtx);
        };
        invoke();
        toolInjectListeners.add(invoke);
        const off = () => {
          toolInjectListeners.delete(invoke);
          for (const d of scopeDisposers.splice(0)) d();
        };
        cleanups.push(off);
        return off;
      },
      disposeAll() {
        for (const fn of cleanups.splice(0)) fn();
      },
    };
  };

  const ctx1 = makeCtx();
  const m1 = mountPhoneTools(ctx1, { socketPath, token });
  assert.equal(m1.active, true);
  assert.equal(m1.registered, 16);
  assert.equal(currentTools.map.has('phone_apps'), true);
  assert.equal(currentTools.map.has('phone_batch'), true);

  // Scenario A: Overlapping hot-reload — mount #2 starts BEFORE mount #1 disposes on the SAME `tools` registry!
  // Previously, mount #2 hit "already registered" and skipped all tools, then mount #1's dispose() deleted them all!
  const ctx2 = makeCtx();
  const m2 = mountPhoneTools(ctx2, { socketPath, token });
  assert.equal(m2.active, true);
  assert.equal(m2.registered, 16);
  assert.equal(currentTools.map.has('phone_apps'), true);

  // Now mount #1 disposes late: MUST NOT wipe mount #2's tools!
  m1.dispose();
  ctx1.disposeAll();
  assert.equal(currentTools.map.has('phone_apps'), true, 'late dispose of previous gbridge instance must not erase new phone_apps');
  assert.equal(currentTools.map.has('phone_batch'), true);
  assert.equal(currentTools.map.size, 16);

  // Scenario B: Cordis replaces `tools` service with a brand-new ToolRuntime instance (cordis.patch.yml reload)!
  const oldTools = currentTools;
  currentTools = createStrictToolsRegistry();
  for (const listener of [...toolInjectListeners]) listener();

  assert.equal(oldTools.map.size, 0, 'old tools instance cleaned up cleanly');
  assert.equal(currentTools.map.size, 16, 'new tools instance immediately receives all 16 phone_* tools');
  assert.equal(currentTools.map.has('phone_apps'), true);
  assert.equal(currentTools.map.has('phone_virtual_display'), true);

  m2.dispose();
  ctx2.disposeAll();
  assert.equal(currentTools.map.size, 0);
});

test('phone_batch & compact tree output render compact readable text without double-escaped JSON', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gbridge-fast-phone-'));
  const socketPath = join(dir, 'phone.sock');
  const token = 'tok-fast';
  const received = [];
  const daemon = createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      received.push(JSON.parse(Buffer.concat(chunks).toString('utf8')));
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        ok: true,
        completedSteps: 3,
        totalSteps: 3,
        display: 'virtual',
        displayId: 7,
        package: 'com.example.demo',
        appLabel: '演示应用',
        tree: 'pkg: com.example.demo (演示应用) display=virtual(720x1560)\nn0 btn "搜索" [640,120]',
      }));
    });
  });
  await new Promise((r) => daemon.listen(socketPath, r));

  const tools = createStrictToolsRegistry();
  const promptSections = [];
  const ctx = {
    get: (k) => (k === 'tools' ? tools : null),
    on: () => () => {},
    inject: (deps, cb) => {
      if (deps.includes('tools')) {
        cb({ tools, get: () => tools, effect: (fn) => fn() });
      }
      if (deps.includes('systemPrompt')) {
        const sp = {
          getSectionOrder: () => 60,
          section: (sec) => {
            promptSections.push(sec);
            return () => {};
          },
        };
        cb({ systemPrompt: sp, get: () => sp, effect: (fn) => fn() });
      }
      return () => {};
    },
  };

  const mounted = mountPhoneTools(ctx, { socketPath, token });
  t.after(() => {
    mounted.dispose();
    daemon.closeAllConnections?.();
    daemon.close();
    rmSync(dir, { recursive: true, force: true });
  });

  assert.equal(promptSections.length, 1);
  assert.equal(promptSections[0].name, 'grassbag:phone-control');
  assert.match(promptSections[0].text(), /phone_batch/);

  const batchTool = tools.map.get('phone_batch');
  const out = await batchTool.execute(
    {
      actions: [
        { type: 'open', appName: '演示应用' },
        { type: 'type', nodeId: 'n1', text: 'hello', submit: true },
      ],
      observe: 'diff',
    },
    { agent: { session: { id: 's-1' } }, turnId: 't-1' },
  );
  assert.equal(out.ok, true);
  assert.equal(received[0].tool, 'phone_batch');

  const rendered = renderPhoneToolOutput('phone_batch', out);
  assert.equal(rendered.length, 1);
  assert.equal(rendered[0].type, 'text');
  assert.ok(rendered[0].text.includes('\npkg: com.example.demo (演示应用) display=virtual(720x1560)\nn0 btn "搜索" [640,120]'));

  const summary = summarizeTool(
    'phone_batch',
    { actions: [{ type: 'tap' }, { type: 'type' }, { type: 'key' }] },
    JSON.stringify({ ok: true, completedSteps: 3, totalSteps: 3, appLabel: '演示应用' }),
  );
  assert.equal(summary.title, 'phone_batch · 连续执行 3 步');
  assert.equal(summary.summary, '演示应用 · 完成 3/3 步');
});

test('phone_intent keeps the virtual-screen refusal and never retries on main', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-intent-'));
  const socketPath = join(dir, 'phone.sock');
  const requests = [];
  const refusal = {
    ok: false,
    blocked: true,
    reason: 'system_intent_requires_main_display',
    hint: '系统快捷动作只支持主屏模式。本次未启动系统动作，也没有自动切到主屏。',
  };
  const daemon = createServer((req, res) => {
    if (req.url !== '/v1/tool') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end('{"ok":true}');
      return;
    }
    let body = '';
    req.setEncoding('utf8');
    req.on('data', (chunk) => { body += chunk; });
    req.on('end', () => {
      requests.push(JSON.parse(body));
      res.writeHead(403, { 'content-type': 'application/json' });
      res.end(JSON.stringify(refusal));
    });
  });
  await new Promise((r) => daemon.listen(socketPath, r));
  const tools = createStrictToolsRegistry();
  const mounted = mountPhoneTools({ get: (k) => k === 'tools' ? tools : null, on: () => () => {} },
    { socketPath, token: 'private-synthetic-fixture' });
  t.after(() => {
    mounted.dispose();
    daemon.closeAllConnections?.();
    daemon.close();
    rmSync(dir, { recursive: true, force: true });
  });
  const tool = tools.map.get('phone_intent');
  assert.equal((await tool.execute({ kind: 'share', text: 'synthetic' }, {})).reason, refusal.reason);
  assert.equal(requests.length, 1);
  assert.equal(requests[0].tool, 'phone_intent');
  assert.equal(requests[0].args.display, undefined);
  assert.match(renderPhoneToolOutput('phone_intent', refusal)[0].text, /没有自动切到主屏/);
});
