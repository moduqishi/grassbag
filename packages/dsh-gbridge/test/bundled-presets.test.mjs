import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, test } from 'node:test';

import {
  deleteLocalPreset,
  disposeAllLiveLocalPresets,
  ensureBundledPresetsSeeded,
  ensureBundledSkillsSeeded,
  ensureLiveLocalPresetsSynced,
  getBundledPresetsDir,
  listBundledPresets,
  listPresetsEnriched,
  readPresetEnriched,
  updateLocalPreset,
} from '../lib/preset-manager.js';

const cleanupDirs = [];

function makeRoot() {
  const dir = mkdtempSync(join(tmpdir(), 'gb-bundled-preset-'));
  cleanupDirs.push(dir);
  return dir;
}

afterEach(async () => {
  await disposeAllLiveLocalPresets();
  delete process.env.GB_BUNDLED_PRESETS_DIR;
  delete process.env.GB_JS_YAML_DISABLED;
  const { rmSync } = await import('node:fs');
  for (const dir of cleanupDirs.splice(0)) {
    try {
      rmSync(dir, { recursive: true, force: true });
    } catch {
      /* best effort */
    }
  }
});

function makeFakeHost({ withGateway = true } = {}) {
  const registered = new Map();
  const installedBundles = new Map();
  const agentPresets = {
    definitions: new Map(),
    async register(def) {
      registered.set(def.id, def);
      agentPresets.definitions.set(def.id, def);
      return () => {
        registered.delete(def.id);
        agentPresets.definitions.delete(def.id);
      };
    },
  };
  const ctx = {
    agentPresets,
    logger: { warn() {}, debug() {}, info() {} },
  };
  const gateway = withGateway
    ? {
        has: (ep) => [
          'agentPresets/list',
          'agentPresets/read',
          'pluginManager/installBundle',
          'pluginManager/removeBundle',
          'pluginManager/listBundles',
          'settings/read',
          'settings/update',
        ].includes(ep),
        async call(ep, args) {
          if (ep === 'agentPresets/list') {
            return {
              presets: [...registered.values()].map((d) => ({
                id: d.id,
                name: d.name,
                description: d.description,
                isDefault: false,
              })),
            };
          }
          if (ep === 'agentPresets/read') {
            const def = registered.get(args.agentPreset);
            if (!def) throw Object.assign(new Error('not live'), { status: 404 });
            return { agentPreset: def.id, name: def.name, content: '' };
          }
          if (ep === 'pluginManager/installBundle') {
            const pkg = JSON.parse(readFileSync(join(args.spec, 'package.json'), 'utf8'));
            installedBundles.set(pkg.name, { name: pkg.name, enabled: true, removable: true, official: false });
            return { application: 'restart-required', name: pkg.name };
          }
          if (ep === 'pluginManager/removeBundle') {
            installedBundles.delete(args.name);
            return { application: 'applied' };
          }
          if (ep === 'pluginManager/listBundles') return [...installedBundles.values()];
          if (ep === 'settings/read') return { value: { selectedDefault: 'standard' } };
          if (ep === 'settings/update') return { ok: true };
          return {};
        },
      }
    : null;
  return { ctx, gateway, registered, installedBundles };
}

test('ships the xiaomajiang preset bundle with the plugin package', async () => {
  const bundled = await listBundledPresets();
  assert.equal(bundled.length, 1);
  const lcs = bundled[0];
  assert.equal(lcs.id, 'lcs');
  assert.equal(lcs.name, '小码酱');
  assert.equal(lcs.revision, 2);
  assert.equal(lcs.contentHash.length, 64);
  assert.ok(getBundledPresetsDir().endsWith('/presets/'));
  const patch = readFileSync(join(getBundledPresetsDir(), 'xiaomajiang', 'cordis.patch.yml'), 'utf8');
  assert.match(patch, /@deepseek-ai\/dsh-agent-preset/);
  assert.match(patch, /@deepseek-ai\/dsh-persona/);

  // Precompiled live-registration definition must stay in sync with the packaged YAML.
  assert.ok(lcs.definition, 'bundled preset should ship preset.definition.json');
  assert.equal(lcs.definition.id, 'lcs');
  assert.equal(lcs.definition.name, '小码酱');
  assert.equal(lcs.definition.plugins.length, 28);
  const sidecar = JSON.parse(readFileSync(join(getBundledPresetsDir(), 'xiaomajiang', 'preset.definition.json'), 'utf8'));
  assert.equal(sidecar.sourceSha256, lcs.contentHash);
  const pwsh = JSON.stringify(lcs.definition.plugins).match(/tool-pwsh/);
  assert.ok(pwsh, 'sidecar keeps the pwsh/bash tool split');
});

test('fresh install seeds, live-registers and exposes the bundled preset', async () => {
  const root = makeRoot();
  const { ctx, gateway, registered } = makeFakeHost();
  ctx.gbridgePresetsRoot = root;

  const summary = await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
  assert.deepEqual(summary.seeded, ['lcs']);
  assert.equal(summary.errors.length, 0);

  const dir = join(root, 'lcs');
  assert.ok(existsSync(join(dir, 'package.json')));
  assert.ok(existsSync(join(dir, 'cordis.patch.yml')));
  assert.ok(existsSync(join(dir, 'prompt-inject.md')));
  const pkg = JSON.parse(readFileSync(join(dir, 'package.json'), 'utf8'));
  assert.equal(pkg.grassbagPreset.bundled, true);
  assert.equal(pkg.grassbagPreset.bundledRev, 2);
  assert.equal(pkg.grassbagPreset.contentHash.length, 64);

  assert.ok(registered.has('lcs'), 'preset should be live-registered immediately');
  assert.ok(existsSync(join(root, '.grassbag-bundled-state.json')));

  const listed = await listPresetsEnriched({ ctx, gateway, peer: null });
  const entry = listed.presets.find((p) => p.id === 'lcs');
  assert.ok(entry, 'bundled preset must appear in /presets');
  assert.equal(entry.name, '小码酱');
  assert.equal(entry.bundled, true);
  assert.equal(entry.pendingRestart, false);

  const detail = await readPresetEnriched({ ctx, gateway, peer: null, presetId: 'lcs' });
  assert.equal(detail.bundled, true);
  assert.ok(detail.personaPrefix.includes('Little Code Sauce'));
  assert.ok(detail.plugins.length > 0);
});

test('seeding is idempotent and does not rewrite an up-to-date bundled preset', async () => {
  const root = makeRoot();
  const { ctx, gateway } = makeFakeHost();
  ctx.gbridgePresetsRoot = root;

  await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
  const patchBefore = readFileSync(join(root, 'lcs', 'cordis.patch.yml'), 'utf8');

  await disposeAllLiveLocalPresets();
  const summary = await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
  assert.deepEqual(summary.seeded, []);
  assert.deepEqual(summary.adopted, ['lcs']);
  // Content must stay byte-identical; only the manifest timestamps may refresh.
  assert.equal(readFileSync(join(root, 'lcs', 'cordis.patch.yml'), 'utf8'), patchBefore);

  await disposeAllLiveLocalPresets();
  const third = await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
  assert.deepEqual(third.adopted, ['lcs']);
  assert.equal(readFileSync(join(root, 'lcs', 'cordis.patch.yml'), 'utf8'), patchBefore);
});

test('boot sync seeds bundled presets before registering local ones (old install upgrade path)', async () => {
  const root = makeRoot();
  // Simulate a pre-existing DSH home from an older GrassBag build: an unrelated local preset only.
  mkdirSync(join(root, 'mine'), { recursive: true });
  writeFileSync(join(root, 'mine', 'package.json'), JSON.stringify({ name: 'grassbag-preset-mine', version: '1.0.0' }));
  writeFileSync(
    join(root, 'mine', 'cordis.patch.yml'),
    [
      '- insert:',
      '    - id: preset-mine',
      '      name: \'@deepseek-ai/dsh-agent-preset\'',
      '      config:',
      '        id: mine',
      '        name: 我的预设',
      '        plugins:',
      '          - id: tool-bash',
      '            name: \'@deepseek-ai/dsh-tool-bash\'',
      '',
    ].join('\n'),
  );

  const { ctx, gateway, registered } = makeFakeHost();
  ctx.gbridgePresetsRoot = root;

  const count = await ensureLiveLocalPresetsSynced(ctx, ctx.logger);
  assert.ok(count >= 1);
  assert.ok(existsSync(join(root, 'mine', 'package.json')), 'existing local presets must survive seeding');
  // Registration of plain-YAML local presets needs js-yaml; the bundled one must not.
  assert.ok(registered.has('lcs'), 'upgraded install must get the bundled preset without manual import');
});

test('user-modified copy of a bundled preset is preserved on re-seed', async () => {
  const root = makeRoot();
  const { ctx, gateway } = makeFakeHost();
  ctx.gbridgePresetsRoot = root;
  await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });

  const patchPath = join(root, 'lcs', 'cordis.patch.yml');
  const edited = `${readFileSync(patchPath, 'utf8')}\n# user edit\n`;
  writeFileSync(patchPath, edited);

  await disposeAllLiveLocalPresets();
  const summary = await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
  assert.deepEqual(summary.kept, ['lcs']);
  assert.equal(readFileSync(patchPath, 'utf8'), edited);
});

test('deleting a bundled preset is remembered and does not resurrect it', async () => {
  const root = makeRoot();
  const { ctx, gateway } = makeFakeHost();
  ctx.gbridgePresetsRoot = root;
  await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });

  await deleteLocalPreset({ ctx, gateway, hub: null, peer: null, presetId: 'lcs' });
  assert.equal(existsSync(join(root, 'lcs')), false);

  await disposeAllLiveLocalPresets();
  const summary = await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
  assert.deepEqual(summary.skipped, ['lcs']);
  assert.equal(existsSync(join(root, 'lcs')), false);
});

test('a newer bundled revision upgrades an untouched seeded preset', async () => {
  const root = makeRoot();
  const bundledRoot = makeRoot();
  const { ctx, gateway } = makeFakeHost();
  ctx.gbridgePresetsRoot = root;

  await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
  const originalPatch = readFileSync(join(root, 'lcs', 'cordis.patch.yml'), 'utf8');

  // Publish a rev 3 bundle in a private bundled-presets dir.
  const presetDir = join(bundledRoot, 'xiaomajiang');
  mkdirSync(presetDir, { recursive: true });
  writeFileSync(
    join(presetDir, 'package.json'),
    JSON.stringify({
      name: 'grassbag-preset-lcs',
      version: '1.1.0',
      dsh: { bundle: { patch: './cordis.patch.yml' } },
      grassbagPreset: { id: 'lcs', name: '小码酱', bundled: true, bundledRev: 3 },
    }),
  );
  writeFileSync(join(presetDir, 'cordis.patch.yml'), `${originalPatch}\n# rev 3\n`);
  process.env.GB_BUNDLED_PRESETS_DIR = bundledRoot;

  await disposeAllLiveLocalPresets();
  const summary = await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
  assert.deepEqual(summary.upgraded, ['lcs']);
  assert.match(readFileSync(join(root, 'lcs', 'cordis.patch.yml'), 'utf8'), /# rev 3/);
});

test('a legacy pre-0.4 broken bundled preset is upgraded to the 0.4-compatible revision', async () => {
  const root = makeRoot();
  const { ctx, gateway, registered } = makeFakeHost();
  ctx.gbridgePresetsRoot = root;

  // Simulate a device that seeded the rev-1 (pre-0.4) preset: the on-disk patch still has the
  // legacy `delegation` group carrying `workflow-ptc`, which 0.4 refuses to start.
  const legacyPatch = [
    '- insert:',
    '    - id: preset-lcs',
    "      name: '@deepseek-ai/dsh-agent-preset'",
    '      config:',
    '        id: lcs',
    '        plugins:',
    '          - id: persona',
    "            name: '@deepseek-ai/dsh-persona'",
    '          - id: delegation',
    '            name: cordis:group',
    '            group: true',
    '            isolate:',
    '              workflowEngine: true',
    '            config:',
    '              - id: workflow-ptc',
    "                name: '@deepseek-ai/dsh-workflow-ptc'",
    '              - id: tool-workflow',
    "                name: '@deepseek-ai/dsh-tool-workflow'",
    '          - id: tool-bash',
    "            name: '@deepseek-ai/dsh-tool-bash'",
    '',
  ].join('\n');
  const legacyHash = createHash('sha256').update(legacyPatch, 'utf8').digest('hex');
  mkdirSync(join(root, 'lcs'), { recursive: true });
  writeFileSync(
    join(root, 'lcs', 'package.json'),
    JSON.stringify({
      name: 'grassbag-preset-lcs',
      version: '1.0.0',
      dsh: { bundle: { patch: './cordis.patch.yml' } },
      grassbagPreset: { id: 'lcs', name: '小码酱', bundled: true, bundledRev: 1, contentHash: legacyHash },
    }),
  );
  writeFileSync(join(root, 'lcs', 'cordis.patch.yml'), legacyPatch);

  const summary = await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
  assert.deepEqual(summary.upgraded, ['lcs']);
  assert.deepEqual(summary.kept, []);

  const onDisk = readFileSync(join(root, 'lcs', 'cordis.patch.yml'), 'utf8');
  assert.ok(!onDisk.includes('dsh-workflow-ptc'), 'legacy workflow-ptc must be gone after upgrade');
  assert.ok(!onDisk.includes('- id: delegation'), 'legacy delegation group must be gone after upgrade');
  assert.ok(registered.has('lcs'), 'upgraded preset must be live-registered');
});

test('bundled preset live-registers from the precompiled definition even without js-yaml', async () => {
  process.env.GB_JS_YAML_DISABLED = '1';
  const root = makeRoot();
  const { ctx, gateway, registered } = makeFakeHost();
  ctx.gbridgePresetsRoot = root;

  const summary = await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
  assert.deepEqual(summary.seeded, ['lcs']);
  assert.equal(summary.errors.length, 0);
  assert.ok(registered.has('lcs'), 'sidecar definition must register without js-yaml');

  const def = registered.get('lcs');
  assert.equal(def.id, 'lcs');
  assert.equal(def.plugins.length, 28);
  const persona = def.plugins.find((p) => p.id === 'persona');
  assert.ok(persona.config.prefix.includes('Little Code Sauce'));

  // Platform switches are resolved locally. Only the host package check needs Cordis's baseUrl.
  assert.deepEqual(def.plugins.filter((row) => JSON.stringify(row).includes('__jsExpr')).map((row) => row.id),
    ['progress-updates']);
  const pwsh = def.plugins.find((p) => p.id === 'tool-pwsh');
  const bash = def.plugins.find((p) => p.id === 'tool-bash');
  assert.equal(bash.disabled, process.platform === 'win32');
  assert.equal(pwsh.disabled, process.platform !== 'win32');

  const listed = await listPresetsEnriched({ ctx, gateway, peer: null });
  assert.equal(listed.presets.find((p) => p.id === 'lcs')?.pendingRestart, false);
});

test('falls back to pluginManager/installBundle when live registration is unavailable', async () => {
  const root = makeRoot();
  const { gateway, installedBundles } = makeFakeHost();
  const ctx = { gbridgePresetsRoot: root, logger: { warn() {}, debug() {}, info() {} } };

  const summary = await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
  assert.deepEqual(summary.seeded, ['lcs']);
  assert.ok([...installedBundles.values()].some((b) => b.name === 'grassbag-preset-lcs'));
});

test('user edits to a bundled preset survive multiple restarts without being wiped back to stock', async () => {
  const root = makeRoot();
  const { ctx, gateway } = makeFakeHost();
  ctx.gbridgePresetsRoot = root;

  await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });

  await updateLocalPreset({
    ctx,
    gateway,
    hub: null,
    peer: null,
    presetId: 'lcs',
    body: {
      name: '小码酱自定义版',
      description: '我的定制描述',
      personaPrefix: '我是定制小码酱。',
    },
  });

  // Verify package.json grassbagPreset.name and prompt-inject.md updated cleanly (no stale overwrite).
  const pkgAfterEdit = JSON.parse(readFileSync(join(root, 'lcs', 'package.json'), 'utf8'));
  assert.equal(pkgAfterEdit.grassbagPreset.name, '小码酱自定义版');
  assert.equal(pkgAfterEdit.grassbagPreset.userModified, true);
  assert.equal(readFileSync(join(root, 'lcs', 'prompt-inject.md'), 'utf8'), '我是定制小码酱。');

  // Restart #1, Restart #2, AND Restart #3 must all keep the user's edited preset!
  for (let boot = 1; boot <= 3; boot++) {
    await disposeAllLiveLocalPresets();
    const sum = await ensureBundledPresetsSeeded({ ctx, gateway, peer: null });
    assert.deepEqual(sum.kept, ['lcs'], `boot #${boot} must keep user-modified bundled preset`);
    assert.deepEqual(sum.upgraded, [], `boot #${boot} must never wipe user edits via upgrade`);
    const det = await readPresetEnriched({ ctx, gateway, peer: null, presetId: 'lcs' });
    assert.equal(det.name, '小码酱自定义版', `boot #${boot} name mismatch`);
    assert.equal(det.description, '我的定制描述', `boot #${boot} description mismatch`);
    assert.equal(det.personaPrefix.trim(), '我是定制小码酱。', `boot #${boot} persona mismatch`);
  }
});

test('ships and auto-seeds grassbag-miniapp-builder SKILL.md for all DSH presets without overwriting user edits', async () => {
  const prevHome = process.env.DSH_HOME;
  const fakeDshHome = makeRoot();
  process.env.DSH_HOME = fakeDshHome;
  try {
    const first = await ensureBundledSkillsSeeded({ logger: { warn() {}, info() {} } });
    assert.ok(first.seeded.includes('grassbag-miniapp-builder'));
    const skillPath = join(fakeDshHome, 'skills', 'grassbag-miniapp-builder', 'SKILL.md');
    assert.equal(existsSync(skillPath), true);
    const body = readFileSync(skillPath, 'utf8');
    assert.match(body, /name:\s*grassbag-miniapp-builder/);
    assert.match(body, /gb-miniapp-patch/);
    assert.match(body, /modifiers\(\)/);

    // Re-seeding is idempotent
    const second = await ensureBundledSkillsSeeded({ logger: { warn() {}, info() {} }, force: true });
    assert.ok(second.kept.includes('grassbag-miniapp-builder'));

    // User edits are preserved across restarts
    writeFileSync(skillPath, `${body}\n# user-custom-rule\n`, 'utf8');
    const third = await ensureBundledSkillsSeeded({ logger: { warn() {}, info() {} }, force: true });
    assert.ok(third.kept.includes('grassbag-miniapp-builder'));
    assert.match(readFileSync(skillPath, 'utf8'), /# user-custom-rule/);
  } finally {
    if (prevHome === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = prevHome;
  }
});
