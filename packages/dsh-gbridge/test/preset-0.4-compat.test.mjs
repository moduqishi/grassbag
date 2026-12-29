import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { runInNewContext } from 'node:vm';
import { fileURLToPath } from 'node:url';

import {
  DEFAULT_STANDARD_PLUGINS_TAIL,
  DSH_PROGRESS_UPDATES_PACKAGE,
  buildCordisPresetPatchYaml,
  registerLocalPresetLive,
  unregisterLocalPresetLive,
  normalizeToCordisPatchYaml,
  DSH_REMOVED_WORKFLOW_PLUGINS,
  DSH_TOOL_REGISTRY_PTC_PACKAGE,
  DSH_TOOL_SUBAGENT_PACKAGE,
  normalizePresetDefinitionForCompatibility,
  normalizePresetPatchYamlForCompatibility,
  normalizePresetPluginsForCompatibility,
} from '../lib/preset-manager.js';

const __dirname = dirname(fileURLToPath(import.meta.url));

// Mirrors the pre-0.4 legacy `delegation` group that shipped with the bundled 小码酱 preset:
// a cordis:group carrying the subagent trio, `workflow-ptc`, and `tool-workflow`.
const LEGACY_DELEGATION_GROUP = {
  id: 'delegation',
  name: 'cordis:group',
  group: true,
  isolate: { workflowEngine: true },
  config: [
    { id: 'tool-subagent-control', name: '@deepseek-ai/dsh-tool-subagent-control' },
    {
      id: 'tool-subagent',
      name: DSH_TOOL_SUBAGENT_PACKAGE,
      config: { provider: 'spawn', toolName: 'subagent', modelSelectionSettings: true },
    },
    {
      id: 'tool-subagent-fork',
      name: DSH_TOOL_SUBAGENT_PACKAGE,
      config: { provider: 'fork', toolName: 'subagent_fork' },
    },
    { id: 'workflow-ptc', name: '@deepseek-ai/dsh-workflow-ptc', config: { provider: 'spawn' } },
    { id: 'tool-workflow', name: '@deepseek-ai/dsh-tool-workflow' },
  ],
};

function findById(plugins, id) {
  return plugins.find((p) => p && p.id === id);
}

test('0.4 compat: object-tree normalization removes every removed workflow plugin', () => {
  const plugins = [
    { id: 'a', name: '@deepseek-ai/dsh-workflow' },
    { id: 'b', name: '@deepseek-ai/dsh-workflow-ptc' },
    { id: 'c', name: '@deepseek-ai/dsh-tool-workflow' },
    { id: 'd', name: '@deepseek-ai/dsh-client-ui-workflow-run' },
    { id: 'keep', name: '@deepseek-ai/dsh-tool-bash' },
  ];
  const out = normalizePresetPluginsForCompatibility(plugins);
  const names = out.map((p) => p.name);
  assert.deepEqual(names, ['@deepseek-ai/dsh-tool-bash', DSH_TOOL_REGISTRY_PTC_PACKAGE]);
});

test('0.4 compat: object-tree normalization flattens delegation and strips workflowEngine isolate', () => {
  const plugins = [
    { id: 'persona', name: '@deepseek-ai/dsh-persona' },
    LEGACY_DELEGATION_GROUP,
    {
      id: 'planning',
      name: 'cordis:group',
      group: true,
      isolate: { planMode: true },
      config: [{ id: 'plan-mode', name: '@deepseek-ai/dsh-plan-mode' }],
    },
  ];
  const out = normalizePresetPluginsForCompatibility(plugins);
  assert.equal(findById(out, 'delegation'), undefined, 'delegation group must be removed');
  assert.ok(findById(out, 'tool-subagent-control'), 'subagent-control lifted to top level');
  assert.ok(findById(out, 'tool-subagent-fork'), 'subagent-fork lifted to top level');
  assert.equal(findById(out, 'workflow-ptc'), undefined);
  assert.equal(findById(out, 'tool-workflow'), undefined);

  const planning = findById(out, 'planning');
  assert.deepEqual(planning.isolate, { planMode: true }, 'non-delegation group isolate is preserved');
  assert.equal(planning.config.length, 1, 'non-delegation group children are preserved');
});

test('0.4 compat: modelSelectionSettings migrates to modelSelection + modelDiscovery', () => {
  const out = normalizePresetPluginsForCompatibility([
    {
      id: 'tool-subagent',
      name: DSH_TOOL_SUBAGENT_PACKAGE,
      config: { provider: 'spawn', toolName: 'subagent', modelSelectionSettings: true },
    },
  ]);
  const sub = findById(out, 'tool-subagent');
  assert.deepEqual(sub.config, {
    provider: 'spawn',
    toolName: 'subagent',
    modelSelection: true,
    modelDiscovery: true,
  });
});

test('0.4 compat: modelSelectionSettings:false drops the key without adding selection flags', () => {
  const out = normalizePresetPluginsForCompatibility([
    {
      id: 'tool-subagent',
      name: DSH_TOOL_SUBAGENT_PACKAGE,
      config: { provider: 'fork', toolName: 'subagent_fork', modelSelectionSettings: false },
    },
  ]);
  const sub = findById(out, 'tool-subagent');
  assert.deepEqual(sub.config, { provider: 'fork', toolName: 'subagent_fork' });
});

test('0.4 compat: existing modelSelection/modelDiscovery are never duplicated', () => {
  const out = normalizePresetPluginsForCompatibility([
    {
      id: 'tool-subagent',
      name: DSH_TOOL_SUBAGENT_PACKAGE,
      config: { provider: 'spawn', toolName: 'subagent', modelSelectionSettings: true, modelSelection: true },
    },
  ]);
  const sub = findById(out, 'tool-subagent');
  assert.deepEqual(sub.config, { provider: 'spawn', toolName: 'subagent', modelSelection: true, modelDiscovery: true });
});

test('0.4 compat: tool-registry-ptc is added once and only when PTC capability was removed', () => {
  // Already migrated preset keeps its single registry row and does not gain a duplicate.
  const already = [{ id: 'tool-registry-ptc', name: DSH_TOOL_REGISTRY_PTC_PACKAGE }];
  assert.deepEqual(normalizePresetPluginsForCompatibility(already), already);

  // A preset without legacy PTC capability must not gain a registry row.
  const noPtc = [{ id: 'tool-bash', name: '@deepseek-ai/dsh-tool-bash' }];
  assert.deepEqual(normalizePresetPluginsForCompatibility(noPtc), noPtc);

  // Legacy PTC capability triggers exactly one registry row.
  const withPtc = [{ id: 'workflow-ptc', name: '@deepseek-ai/dsh-workflow-ptc' }];
  const migrated = normalizePresetPluginsForCompatibility(withPtc);
  assert.equal(migrated.filter((p) => p.name === DSH_TOOL_REGISTRY_PTC_PACKAGE).length, 1);
});

test('0.4 compat: normalization is idempotent and preserves unknown plugins/config', () => {
  const plugins = [
    { id: 'persona', name: '@deepseek-ai/dsh-persona' },
    LEGACY_DELEGATION_GROUP,
    { id: 'custom', name: '@deepseek-ai/dsh-custom', config: { flag: true, nested: { a: 1 } } },
  ];
  const once = normalizePresetPluginsForCompatibility(plugins);
  const twice = normalizePresetPluginsForCompatibility(once);
  assert.deepEqual(twice, once);
  const custom = findById(twice, 'custom');
  assert.deepEqual(custom.config, { flag: true, nested: { a: 1 } });
});

test('0.4 compat: non-array / non-object inputs pass through unchanged', () => {
  assert.equal(normalizePresetPluginsForCompatibility(undefined), undefined);
  assert.equal(normalizePresetPluginsForCompatibility(null), null);
  assert.equal(normalizePresetPluginsForCompatibility('x'), 'x');
  assert.equal(normalizePresetDefinitionForCompatibility(null), null);
  assert.deepEqual(normalizePresetDefinitionForCompatibility({ id: 'x' }), { id: 'x' });
});

test('0.4 compat: definition wrapper normalizes plugins but keeps metadata', () => {
  const def = { id: 'lcs', name: '小码酱', description: 'd', order: 5, plugins: [LEGACY_DELEGATION_GROUP] };
  const out = normalizePresetDefinitionForCompatibility(def);
  assert.equal(out.id, 'lcs');
  assert.equal(out.name, '小码酱');
  assert.equal(out.order, 5);
  assert.equal(findById(out.plugins, 'delegation'), undefined);
  assert.ok(findById(out.plugins, 'tool-subagent'));
});

const LEGACY_YAML = [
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
  '              - id: tool-subagent-control',
  "                name: '@deepseek-ai/dsh-tool-subagent-control'",
  '              - id: tool-subagent',
  "                name: '@deepseek-ai/dsh-tool-subagent'",
  '                config:',
  '                  provider: spawn',
  '                  toolName: subagent',
  '                  modelSelectionSettings: true',
  '              - id: tool-subagent-fork',
  "                name: '@deepseek-ai/dsh-tool-subagent'",
  '                config:',
  '                  provider: fork',
  '                  toolName: subagent_fork',
  '              - id: workflow-ptc',
  "                name: '@deepseek-ai/dsh-workflow-ptc'",
  '                config:',
  '                  provider: spawn',
  '              - id: tool-workflow',
  "                name: '@deepseek-ai/dsh-tool-workflow'",
  '          - id: tool-bash',
  "            name: '@deepseek-ai/dsh-tool-bash'",
  "            disabled: !!js process.platform === 'win32'",
  '',
].join('\n');

test('0.4 compat: YAML normalization migrates a legacy cordis.patch.yml in place', () => {
  const out = normalizePresetPatchYamlForCompatibility(LEGACY_YAML);
  assert.ok(!out.includes('dsh-workflow-ptc'), 'workflow-ptc removed');
  assert.ok(!out.includes('dsh-tool-workflow'), 'tool-workflow removed');
  assert.ok(!/^\s+- id: delegation/m.test(out), 'delegation group removed');
  assert.ok(!out.includes('workflowEngine'), 'workflowEngine isolate stripped');
  assert.ok(!out.includes('modelSelectionSettings'), 'modelSelectionSettings removed');
  assert.ok(/modelSelection: true/.test(out), 'modelSelection added');
  assert.ok(/modelDiscovery: true/.test(out), 'modelDiscovery added');
  assert.ok(out.includes(DSH_TOOL_REGISTRY_PTC_PACKAGE), 'tool-registry-ptc added');
  assert.ok(out.includes("disabled: !!js process.platform === 'win32'"), '!!js tag preserved verbatim');
});

test('0.4 compat: YAML normalization is idempotent', () => {
  const once = normalizePresetPatchYamlForCompatibility(LEGACY_YAML);
  const twice = normalizePresetPatchYamlForCompatibility(once);
  assert.equal(twice, once);
});

test('0.4 compat: YAML normalization preserves CRLF when input uses CRLF', () => {
  const out = normalizePresetPatchYamlForCompatibility(LEGACY_YAML.replace(/\n/g, '\r\n'));
  assert.ok(out.includes('\r\n'), 'CRLF preserved');
  assert.ok(!out.includes('\r\n\r\n'), 'no accidental blank-line doubling');
});

test('0.4 compat: YAML normalization handles raw child plugin entry-list YAML', () => {
  const raw = [
    '- id: delegation',
    '  name: cordis:group',
    '  group: true',
    '  isolate:',
    '    workflowEngine: true',
    '  config:',
    '    - id: tool-subagent',
    "      name: '@deepseek-ai/dsh-tool-subagent'",
    '      config:',
    '        provider: spawn',
    '        toolName: subagent',
    '        modelSelectionSettings: true',
    '    - id: workflow-ptc',
    "      name: '@deepseek-ai/dsh-workflow-ptc'",
    '',
  ].join('\n');
  const out = normalizePresetPatchYamlForCompatibility(raw);
  assert.ok(!out.includes('delegation'), 'raw delegation group removed');
  assert.ok(!out.includes('dsh-workflow-ptc'));
  assert.ok(!out.includes('modelSelectionSettings'));
  assert.ok(out.includes('modelSelection: true'));
  assert.ok(out.includes('modelDiscovery: true'));
  assert.ok(out.includes(DSH_TOOL_REGISTRY_PTC_PACKAGE));
});

test('0.4 contract: default standard plugin tail includes guarded progress updates', () => {
  assert.ok(DEFAULT_STANDARD_PLUGINS_TAIL.includes(DSH_PROGRESS_UPDATES_PACKAGE));
  for (const removed of DSH_REMOVED_WORKFLOW_PLUGINS) {
    assert.ok(!DEFAULT_STANDARD_PLUGINS_TAIL.includes(removed), `${removed} must be absent`);
  }
  assert.ok(DEFAULT_STANDARD_PLUGINS_TAIL.includes('@deepseek-ai/dsh-tool-registry-ptc'));
  assert.ok(DEFAULT_STANDARD_PLUGINS_TAIL.includes('@deepseek-ai/dsh-tool-cordis'));
  assert.ok(DEFAULT_STANDARD_PLUGINS_TAIL.includes('@deepseek-ai/dsh-tool-document'));
  assert.ok(DEFAULT_STANDARD_PLUGINS_TAIL.includes('modelSelection: true'));
  assert.ok(DEFAULT_STANDARD_PLUGINS_TAIL.includes('modelDiscovery: true'));
  assert.ok(!DEFAULT_STANDARD_PLUGINS_TAIL.includes('modelSelectionSettings'));
  assert.ok(!DEFAULT_STANDARD_PLUGINS_TAIL.includes('workflowEngine'));
  assert.ok(!DEFAULT_STANDARD_PLUGINS_TAIL.includes('- id: delegation'));
});

test('0.4 contract: bundled 小码酱 preset ships the migrated 0.4 plugin table', () => {
  const patchPath = join(__dirname, '..', 'presets', 'xiaomajiang', 'cordis.patch.yml');
  const patch = readFileSync(patchPath, 'utf8');
  const defPath = join(__dirname, '..', 'presets', 'xiaomajiang', 'preset.definition.json');
  const sidecar = JSON.parse(readFileSync(defPath, 'utf8'));

  const ids = sidecar.definition.plugins.map((p) => p.id);
  assert.equal(ids.length, 28);
  for (const removed of DSH_REMOVED_WORKFLOW_PLUGINS) {
    assert.ok(!patch.includes(removed), `${removed} must be absent from bundled patch`);
  }
  assert.ok(!ids.includes('delegation'), 'bundled preset has no delegation group');
  assert.ok(!ids.includes('workflow-ptc'));
  assert.ok(!ids.includes('tool-workflow'));
  assert.ok(ids.includes('tool-registry-ptc'));
  assert.ok(ids.includes('tool-cordis'));
  assert.ok(ids.includes('tool-document'));
  assert.ok(ids.includes('progress-updates'));
  assert.ok(patch.includes(DSH_PROGRESS_UPDATES_PACKAGE));

  const sub = sidecar.definition.plugins.find((p) => p.id === 'tool-subagent');
  assert.deepEqual(sub.config, {
    provider: 'spawn',
    toolName: 'subagent',
    modelSelection: true,
    modelDiscovery: true,
  });
});

// @deepseek-ai/dsh-web-app@0.4.0-rc.1 presets/standard.patch.yml, plus
// the tool-registry-ptc row from presets/ptc.patch.yml after tool-web.
const STANDARD_WITH_PTC = [
  'persona', 'progress-updates', 'agent-instructions', 'time-context', 'tool-bash', 'tool-pwsh',
  'tool-fs', 'tool-fs-search', 'tool-jobs', 'tool-schedule', 'skill-filesystem', 'tool-skill',
  'command-goal', 'tool-goal', 'planning', 'compaction', 'tool-subagent-control', 'tool-subagent',
  'tool-subagent-fork', 'tool-ask-user', 'tool-todo', 'tool-web', 'tool-registry-ptc', 'tool-cordis',
  'present', 'tool-document', 'tool-plugin-manager', 'tool-plugin-market',
];
const bundled = JSON.parse(readFileSync(join(__dirname, '../presets/xiaomajiang/preset.definition.json'), 'utf8'));
const progress = findById(bundled.definition.plugins, 'progress-updates');

test('0.4 contract: the sidecar and both YAML templates agree with the upstream preset rows', () => {
  assert.deepEqual(bundled.definition.plugins.map(({ id }) => id), STANDARD_WITH_PTC);
  for (const yaml of [
    readFileSync(join(__dirname, '../presets/xiaomajiang/cordis.patch.yml'), 'utf8'),
    buildCordisPresetPatchYaml({ id: 'test' }),
  ]) {
    assert.deepEqual([...yaml.matchAll(/^          - id: (\S+)$/gm)].map((m) => m[1]), STANDARD_WITH_PTC);
    assert.ok(yaml.includes('disabled: !!js ' + JSON.stringify(progress.disabled.__jsExpr)));
    assert.equal(normalizePresetPatchYamlForCompatibility(yaml), yaml);
  }
});

test('0.3 contract: all enabled modules exist in the pinned slot, and Cordis skips progress before import', () => {
  const { packages } = JSON.parse(readFileSync(join(__dirname, '../../../runtime/pins/dsh-0.3.0-rc.2.package-lock.json'), 'utf8'));
  const slotHas = (name) => !!packages['node_modules/' + name.split('/').slice(0, 2).join('/')];
  assert.equal(slotHas(DSH_PROGRESS_UPDATES_PACKAGE), false);
  const check = (rows) => {
    for (const row of rows) {
      if (row.group) check(row.config);
      else if (row.id !== 'progress-updates') assert.ok(slotHas(row.name), row.name);
    }
  };
  check(bundled.definition.plugins);
  // Evaluate only the repository-owned guard with inert resolver stubs. No imported YAML is executed.
  const disabled = (profileHas, nodeHas) => runInNewContext(progress.disabled.__jsExpr, {
    baseUrl: 'file:///host/package.json',
    ctx: { get: (key) => key === 'pluginPackages' && profileHas
      ? { packageOf: (name) => name === DSH_PROGRESS_UPDATES_PACKAGE ? {} : undefined }
      : undefined },
    process: { getBuiltinModule: () => ({ createRequire: () => ({ resolve(name) {
      if (nodeHas && name === DSH_PROGRESS_UPDATES_PACKAGE) return '/host/progress.js';
      throw new Error('MODULE_NOT_FOUND');
    } }) }) },
  });
  assert.equal(disabled(false, false), true);
  assert.equal(disabled(true, false), false);
  assert.equal(disabled(false, true), false);
});

test('0.4 live registration upgrades a legacy adopted standard definition without mutating the source', async (t) => {
  const original = { id: 'old', plugins: [
    { id: 'persona', name: '@deepseek-ai/dsh-persona', config: { prefix: 'custom' } },
    LEGACY_DELEGATION_GROUP,
    { id: 'tool-web', name: '@deepseek-ai/dsh-tool-web' },
    { id: 'present', name: '@deepseek-ai/dsh-tool-present' },
  ] };
  let live;
  const ctx = { agentPresets: { register(def) { live = def; return () => {}; } } };
  t.after(() => unregisterLocalPresetLive('adopted'));
  assert.deepEqual(await registerLocalPresetLive(ctx, 'adopted', '', null, original), { registered: true });
  assert.equal(live.id, 'adopted');
  assert.equal(original.plugins[1].id, 'delegation');
  assert.deepEqual(live.plugins[0], original.plugins[0]);
  assert.deepEqual(findById(live.plugins, 'progress-updates'), progress);
  for (const id of ['tool-subagent-control', 'tool-subagent', 'tool-registry-ptc', 'tool-cordis', 'tool-document']) {
    assert.deepEqual(findById(live.plugins, id), findById(bundled.definition.plugins, id));
  }
  assert.deepEqual(normalizePresetDefinitionForCompatibility(live), live);
});

test('legacy imports, overrides and upstream clones preserve capability guards and user configuration', () => {
  const legacy = LEGACY_YAML.replace("name: '@deepseek-ai/dsh-tool-workflow'", "name: '@deepseek-ai/dsh-tool-workflow' # legacy");
  for (const yaml of [
    normalizeToCordisPatchYaml(legacy),
    normalizeToCordisPatchYaml(legacy, { id: 'renamed' }),
    buildCordisPresetPatchYaml({ id: 'clone', basePresetYaml: legacy }),
  ]) {
    assert.doesNotMatch(yaml, /dsh-tool-workflow|workflowEngine|modelSelectionSettings/);
    assert.match(yaml, /interrupt: false/);
    assert.match(yaml, /modelDiscovery: true/);
    assert.ok(yaml.includes('disabled: !!js ' + JSON.stringify(progress.disabled.__jsExpr)));
    assert.equal(normalizePresetPatchYamlForCompatibility(yaml), yaml);
  }
  const upstream = "- id: progress-updates\n  name: '@deepseek-ai/dsh-progress-updates'\n  config:\n    interval: 3\n";
  const clone = buildCordisPresetPatchYaml({ id: 'clone', basePresetYaml: upstream });
  assert.equal(clone.match(/- id: progress-updates/g).length, 1);
  assert.match(clone, /interval: 3/);
  assert.ok(clone.includes('disabled: !!js ' + JSON.stringify(progress.disabled.__jsExpr)));
  const off = upstream + '  disabled: true\n';
  assert.equal(normalizePresetPatchYamlForCompatibility(off), off);
  assert.deepEqual(normalizePresetPluginsForCompatibility([{ ...progress, disabled: true }]), [{ ...progress, disabled: true }]);
});
