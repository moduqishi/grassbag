import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

import {
  DEFAULT_STANDARD_PLUGINS_TAIL,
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

test('0.4 contract: default standard plugin tail matches the real 0.4 preset table minus progress-updates', () => {
  // `@deepseek-ai/dsh-progress-updates` is 0.4-only and is intentionally absent so the shared
  // template still mounts on the 0.3.0-rc.2 embedded runtime.
  assert.ok(!DEFAULT_STANDARD_PLUGINS_TAIL.includes('@deepseek-ai/dsh-progress-updates'));
  assert.ok(!DEFAULT_STANDARD_PLUGINS_TAIL.includes('- id: progress-updates'));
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
  assert.equal(ids.length, 27);
  for (const removed of DSH_REMOVED_WORKFLOW_PLUGINS) {
    assert.ok(!patch.includes(removed), `${removed} must be absent from bundled patch`);
  }
  assert.ok(!ids.includes('delegation'), 'bundled preset has no delegation group');
  assert.ok(!ids.includes('workflow-ptc'));
  assert.ok(!ids.includes('tool-workflow'));
  assert.ok(ids.includes('tool-registry-ptc'));
  assert.ok(ids.includes('tool-cordis'));
  assert.ok(ids.includes('tool-document'));
  // 0.3.0-rc.2 embedded runtime compatibility: no 0.4-only progress-updates plugin row.
  assert.ok(!ids.includes('progress-updates'));
  assert.ok(!/^\s+name:\s*['"]@deepseek-ai\/dsh-progress-updates['"]\s*$/m.test(patch));

  const sub = sidecar.definition.plugins.find((p) => p.id === 'tool-subagent');
  assert.deepEqual(sub.config, {
    provider: 'spawn',
    toolName: 'subagent',
    modelSelection: true,
    modelDiscovery: true,
  });
});
