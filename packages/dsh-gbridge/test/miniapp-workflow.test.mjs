import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { existsSync, mkdtempSync, readFileSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { StreamHub } from '../lib/stream-hub.js';
import { miniAppSessionPolicy, mountMiniAppTools } from '../lib/miniapp-tools.js';
import { validateMiniAppProject } from '../lib/miniapp-validator.js';
import { ensureBundledSkillsSeeded } from '../lib/preset-manager.js';

test('only the effective session preset can attest full access, never tool data or defaults', () => {
  const session = { id: 'ordinary', permissionPreset: 'danger-full-access', policy: 'never' };
  const context = (current, resolve = () => ({})) => ({ get: key => key === 'permissionPresets'
    ? { current, resolve, defaultPreset: 'danger-full-access' } : null });
  const full = () => 'danger-full-access';
  const effective = () => ({ sandbox: full(), approval: 'never' });
  for (const ctx of [null, {}, context(() => { throw Error('not ready'); }), context(full),
    context(full, () => ({ sandbox: full(), approval: 'ask' })),
    context(full, () => ({ sandbox: 'workspace-write', approval: 'never' })),
    context(() => 'auto', effective), context(() => 'future', effective)]) {
    assert.equal(miniAppSessionPolicy(ctx, session), undefined);
  }
  assert.equal(miniAppSessionPolicy(context(() => 'read-only'), session), 'read-only');
  assert.equal(miniAppSessionPolicy(context(full, effective), {}), undefined);
  assert.equal(miniAppSessionPolicy(context(s => s === session ? full() : 'unknown', effective), session), 'full');
});

function attach(hub, { id = 'grassbag-flutter', channels = ['host', 'miniapp:v2'], resume = false, hello = true } = {}) {
  const ws = new EventEmitter();
  ws.frames = [];
  ws.sendJson = frame => ws.frames.push(frame);
  ws.sendText = text => ws.sendJson(JSON.parse(text));
  ws.close = () => ws.emit('close');
  hub.attachClient(ws);
  if (hello) ws.emit('message', JSON.stringify({
    op: 'hello', clientId: id, channels, v: 1,
    ...(resume ? { lastBootId: hub.bootId, resumeFromSeq: 0 } : {}),
  }));
  return ws;
}

function fixture(t, { omit } = {}) {
  const hub = new StreamHub();
  const map = new Map();
  const tools = { register(def) {
    if (omit === def.name) throw new Error('not provided');
    map.set(def.name, def);
    return () => map.delete(def.name);
  }};
  const bridge = mountMiniAppTools({ get: key => key === 'tools' ? tools : null }, { hub });
  t.after(() => { bridge.dispose(); hub.dispose(); });
  return { hub, bridge, map };
}

test('a command only reaches one compatible App, never observers or reconnect replays', async t => {
  const { hub, bridge, map } = fixture(t);
  const observer = attach(hub, { id: 'observer', channels: ['host'] });
  const unready = attach(hub, { hello: false });
  assert.equal(bridge.capabilities().ready, false);
  const app = attach(hub);
  assert.equal(bridge.capabilities().ready, true);
  const pending = map.get('miniapp_call_skill').execute({ appId: 'habit', skillId: 'log', args: { count: 1 } },
    { agent: { session: { id: 'ordinary' } } });
  const request = app.frames.at(-1);
  assert.equal(request.type, 'miniapp.rpc');
  assert.equal(request.data.protocol, 2);
  assert.equal(request.data.sessionId, 'ordinary');
  assert.equal(bridge.resolveRpcResult(request.data.callId, { ok: true, count: 1 }), true);
  assert.equal(bridge.resolveRpcResult(request.data.callId, { ok: true, count: 2 }), false);
  assert.deepEqual(await pending, { ok: true, count: 1 });
  assert.equal(observer.frames.length, 1);
  assert.equal(unready.frames.length, 0);
  assert.equal(hub.ring.length, 0);
  assert.equal(hub.durableRing.length, 0);
  app.close();
  hub.publish('host', 'status', { online: true });
  const reconnected = attach(hub, { resume: true });
  assert.equal(reconnected.frames[0].resumed, true);
  assert.deepEqual(reconnected.frames.slice(1).map(f => f.type), ['status']);
});

test('preflight checks actual registration, receiver count, cancellation and private sessions', async t => {
  const { hub, bridge, map } = fixture(t, { omit: 'miniapp_test' });
  assert.equal(bridge.capabilities().tools.length, 9);
  assert.equal(bridge.capabilities().tools.includes('miniapp_test'), false);
  const build = map.get('miniapp_build');
  assert.ok(build.parameters.properties.proposalId);
  assert.equal((await build.execute({})).code, 'offline');
  const old = attach(hub, { channels: ['host'] });
  assert.equal((await build.execute({})).code, 'legacy');
  const app = attach(hub);
  assert.equal((await build.execute({})).code, 'ambiguous');
  old.close();
  assert.equal((await build.execute({}, { signal: AbortSignal.abort() })).code, 'cancelled');
  assert.equal((await bridge.dispatchRpc('test', {})).code, 'unregistered');
  hub.ephemeralSessions = { isClosedOrDeletedSession: id => id === 'closed-temp' };
  assert.equal((await build.execute({}, { agent: { session: { id: 'closed-temp' } } })).code, 'closed_session');
  assert.equal(app.frames.length, 1);
  const abort = new AbortController();
  const pending = build.execute({ proposalId: 'test-proposal' }, { signal: abort.signal });
  abort.abort();
  const response = await pending;
  assert.equal(response.retryable, false);
  assert.equal(response.code, 'cancelled');
  assert.equal(bridge.resolveRpcResult(app.frames.at(-1).data.callId, { ok: true }), false);
  assert.equal(app.frames.length, 2);
});

test('one builder contract for the installed bridge and the in-App Studio', () => {
  const skillDir = new URL('../skills/grassbag-miniapp-builder/', import.meta.url);
  const file = readFileSync(new URL('SKILL.md', skillDir), 'utf8');
  assert.match(file, /version:\s*5\.0\.0/);
  assert.match(file, /protocol:\s*3/);
  assert.match(file, /proposalId/);
  assert.match(file, /baseRevision/);
  assert.match(file, /miniapp_scaffold/);
  assert.match(file, /miniapp_validate/);
  assert.match(file, /miniapp_preview_push/);
  assert.doesNotMatch(file, /完全兼容|全权限/);

  const refNames = [
    'design-system.md',
    'components-api.md',
    'anti-patterns.md',
    'showcase-templates.md',
  ];
  for (const name of refNames) {
    assert.ok(file.includes(`references/${name}`), `SKILL.md must index references/${name}`);
    const refContent = readFileSync(new URL(`references/${name}`, skillDir), 'utf8');
    assert.ok(refContent.trim().length > 100, `references/${name} must be non-empty`);
  }

  const source = new URL('../../../app/lib/ui_adapter/mini_app_ai_skill.dart', import.meta.url);
  if (!existsSync(source)) return; // Standalone plugin archives have no Flutter source.
  const dart = readFileSync(source, 'utf8');
  assert.ok(dart.includes("skillVersion = '5.0.0'"));
  assert.ok(dart.includes("skillMarkdown = r'''" + file + "'''"));
});

test('ensureBundledSkillsSeeded recursively syncs references/ without clobbering user edits or following symlinks', async (t) => {
  const prevHome = process.env.DSH_HOME;
  const fakeHome = mkdtempSync(join(tmpdir(), 'gb-skill-seed-v5-'));
  process.env.DSH_HOME = fakeHome;
  t.after(() => {
    if (prevHome === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = prevHome;
    rmSync(fakeHome, { recursive: true, force: true });
  });

  const first = await ensureBundledSkillsSeeded({ logger: { warn() {}, info() {} }, force: true });
  assert.equal(first.errors.length, 0);
  assert.ok(first.seeded.includes('grassbag-miniapp-builder'));

  const dstRoot = join(fakeHome, 'skills', 'grassbag-miniapp-builder');
  const expectedFiles = [
    'SKILL.md',
    'references/design-system.md',
    'references/components-api.md',
    'references/anti-patterns.md',
    'references/showcase-templates.md',
  ];
  for (const rel of expectedFiles) {
    const abs = join(dstRoot, rel);
    assert.equal(existsSync(abs), true, `seeded file missing: ${rel}`);
    assert.ok(readFileSync(abs, 'utf8').trim().length > 0);
  }

  // Edit SKILL.md and one reference file, and delete another reference file to test backfill + user preservation.
  const customSkillPath = join(dstRoot, 'SKILL.md');
  const customRefPath = join(dstRoot, 'references', 'design-system.md');
  const removedRefPath = join(dstRoot, 'references', 'anti-patterns.md');
  writeFileSync(customSkillPath, `${readFileSync(customSkillPath, 'utf8')}\n# custom-skill-note\n`, 'utf8');
  writeFileSync(customRefPath, `${readFileSync(customRefPath, 'utf8')}\n# custom-design-note\n`, 'utf8');
  unlinkSync(removedRefPath);

  const second = await ensureBundledSkillsSeeded({ logger: { warn() {}, info() {} }, force: true });
  assert.equal(second.errors.length, 0);
  assert.ok(second.upgraded.includes('grassbag-miniapp-builder'));
  assert.match(readFileSync(customSkillPath, 'utf8'), /# custom-skill-note/);
  assert.match(readFileSync(customRefPath, 'utf8'), /# custom-design-note/);
  assert.equal(existsSync(removedRefPath), true, 'missing reference should be backfilled');

  // Subsequent boot keeps all user customizations untouched.
  const third = await ensureBundledSkillsSeeded({ logger: { warn() {}, info() {} }, force: true });
  assert.equal(third.errors.length, 0);
  assert.ok(third.kept.includes('grassbag-miniapp-builder'));
  assert.match(readFileSync(customSkillPath, 'utf8'), /# custom-skill-note/);
  assert.match(readFileSync(customRefPath, 'utf8'), /# custom-design-note/);

  // Symlink escape inside references/ must be rejected without writing outside target root.
  const outsideFile = join(fakeHome, 'outside-secret.md');
  writeFileSync(outsideFile, 'DO_NOT_TOUCH', 'utf8');
  unlinkSync(removedRefPath);
  symlinkSync(outsideFile, removedRefPath);
  const fourth = await ensureBundledSkillsSeeded({ logger: { warn() {}, info() {} }, force: true });
  assert.ok(fourth.errors.some((e) => e.id === 'grassbag-miniapp-builder'));
  assert.equal(readFileSync(outsideFile, 'utf8'), 'DO_NOT_TOUCH');
});

test('golden anti-rot: every SKILL.md and showcase-templates.md TSX example passes strict validation with zero warnings', () => {
  const skillDir = new URL('../skills/grassbag-miniapp-builder/', import.meta.url);
  const skillMd = readFileSync(new URL('SKILL.md', skillDir), 'utf8');
  const skillTsxBlocks = [...skillMd.matchAll(/(~~~|```)tsx\n([\s\S]*?)\n\1/g)];
  assert.equal(skillTsxBlocks.length, 2, 'SKILL.md must contain 2 runnable minimal TSX examples');

  for (const [idx, match] of skillTsxBlocks.entries()) {
    const res = validateMiniAppProject({
      files: {
        'script.json': JSON.stringify({
          id: `skill-example-${idx + 1}`,
          name: `示例 ${idx + 1}`,
          entryFile: 'index.tsx',
          permissions: ['storage'],
        }),
        'index.tsx': match[2],
      },
      strictDesignAudit: true,
    });
    assert.equal(res.ok, true, `SKILL.md example #${idx + 1} failed: ${JSON.stringify(res)}`);
    assert.deepEqual(res.errors, []);
    assert.deepEqual(res.designWarnings, []);
  }

  const showcaseMd = readFileSync(new URL('references/showcase-templates.md', skillDir), 'utf8');
  const sections = showcaseMd.split(/^## /m).slice(1);
  assert.equal(sections.length, 3, 'showcase-templates.md must contain 3 flagship standalone templates');

  for (const section of sections) {
    const heading = section.split('\n')[0].trim();
    const files = {};
    for (const m of section.matchAll(/```[a-z]+\s+file="([^"]+)"\n([\s\S]*?)\n```/g)) {
      files[m[1]] = m[2];
    }
    assert.ok(files['script.json'], `${heading} must provide script.json`);
    assert.ok(files['index.tsx'], `${heading} must provide index.tsx`);
    assert.ok(files['tests/smoke.test.ts'], `${heading} must provide tests/smoke.test.ts`);

    const res = validateMiniAppProject({ files, strictDesignAudit: true });
    assert.equal(res.ok, true, `${heading} failed validation: ${JSON.stringify(res)}`);
    assert.deepEqual(res.errors, [], `${heading} has errors`);
    assert.deepEqual(res.warnings, [], `${heading} has warnings`);
    assert.deepEqual(res.designWarnings, [], `${heading} has designWarnings`);
  }
});
