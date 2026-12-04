#!/usr/bin/env node
/**
 * Precompute the live-registration definition for a bundled preset.
 *
 * `agentPresets.register(def)` needs the full nested plugin tree (groups, configs, persona prefix).
 * The tolerant regex parser in `lib/preset-manager.js` intentionally flattens that tree, while the
 * authoritative parse requires `js-yaml`, which is not guaranteed to resolve on every host
 * (e.g. CI runners, slim containers). This script bakes the parsed definition into
 * `presets/<dir>/preset.definition.json` so seeding can register bundled presets without any
 * external dependency, with `js-yaml` kept as the fallback for other presets.
 *
 * `!!js` expressions are preserved verbatim as `{ "__jsExpr": "<expr>" }` sentinels and evaluated
 * at load time on the target platform.
 */
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const PLUGIN_DIR = join(HERE, '..');
const PRESETS_DIR = join(PLUGIN_DIR, 'presets');

const jsYaml = await import('js-yaml').then((m) => m.default ?? m);

const jsExprTag = new jsYaml.Type('tag:yaml.org,2002:js', {
  kind: 'scalar',
  construct: (data) => ({ __jsExpr: String(data).trim() }),
});

function findPresetConfig(node) {
  if (!node || typeof node !== 'object') return null;
  if (Array.isArray(node)) {
    for (const item of node) {
      const hit = findPresetConfig(item);
      if (hit) return hit;
    }
    return null;
  }
  if (Array.isArray(node.insert)) {
    const hit = findPresetConfig(node.insert);
    if (hit) return hit;
  }
  if (node.name === '@deepseek-ai/dsh-agent-preset' && node.config && typeof node.config === 'object') {
    return node.config;
  }
  if (typeof node.id === 'string' && Array.isArray(node.plugins)) return node;
  return null;
}

const targets = process.argv.slice(2);
const presetDirs = targets.length > 0
  ? targets.map((t) => join(PLUGIN_DIR, 'presets', t))
  : ['xiaomajiang'].map((t) => join(PRESETS_DIR, t));

for (const presetDir of presetDirs) {
  const patchPath = join(presetDir, 'cordis.patch.yml');
  const patchYaml = readFileSync(patchPath, 'utf8');
  const doc = jsYaml.load(patchYaml, { schema: jsYaml.DEFAULT_SCHEMA.extend([jsExprTag]) });
  const cfg = findPresetConfig(doc);
  if (!cfg || typeof cfg.id !== 'string' || !Array.isArray(cfg.plugins)) {
    throw new Error(`no preset definition found in ${patchPath}`);
  }
  const definition = {
    id: cfg.id.trim(),
    name: typeof cfg.name === 'string' && cfg.name.trim() ? cfg.name.trim() : cfg.id.trim(),
    description: typeof cfg.description === 'string' ? cfg.description : '',
    order: Number.isFinite(Number(cfg.order)) ? Number(cfg.order) : 50,
    plugins: cfg.plugins,
  };
  const payload = {
    schemaVersion: 1,
    source: 'cordis.patch.yml',
    sourceSha256: createHash('sha256').update(patchYaml, 'utf8').digest('hex'),
    definition,
  };
  const outPath = join(presetDir, 'preset.definition.json');
  writeFileSync(outPath, `${JSON.stringify(payload, null, 2)}\n`, 'utf8');
  process.stdout.write(`${outPath}: ${definition.plugins.length} plugins, ${definition.id}\n`);
}
