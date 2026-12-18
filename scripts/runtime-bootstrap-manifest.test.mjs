import assert from 'node:assert/strict';
import { mkdtempSync, existsSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const script = fileURLToPath(
  new URL('../runtime/scripts/build-runtime-bundle.sh', import.meta.url),
);

const run = (dir, env, ...args) => {
  const out = join(dir, 'must-not-exist');
  const child = spawnSync('bash', [script, ...args, '--out', out], {
    env: { PATH: process.env.PATH, ...env }, encoding: 'utf8', timeout: 10000,
  });
  assert.ifError(child.error);
  assert.equal(child.status, 1, child.stdout + child.stderr);
  assert.equal(existsSync(out), false, 'reject before creating assets or attempting downloads');
  return child.stderr;
};

test('thin APK cannot relabel or redirect an immutable locked runtime', () => {
  const dir = mkdtempSync(join(tmpdir(), 'grassbag-runtime-guard-'));
  try {
    assert.match(run(dir, { DSH_VERSION: '99.99.99' }, '--thin'), /cannot override dshVersion/);
    assert.match(run(dir, { DSH_SPEC: '@deepseek-ai\/dsh@99.99.99' }, '--thin'), /cannot override dshSpec/);
    assert.match(run(dir, { NODE_VERSION: '99.99.99' }, '--thin'), /cannot override nodeVersion/);
    assert.match(run(dir, {}, '--thin', '--runtime-tag', 'different-runtime'), /cannot override runtimeTag/);
  } finally {
    rmSync(dir, { force: true, recursive: true });
  }
});

test('a repacked base is rejected before any write or upstream download', () => {
  const dir = mkdtempSync(join(tmpdir(), 'grassbag-runtime-guard-'));
  try {
    const corrupt = join(dir, 'base-arm64.gbag');
    writeFileSync(corrupt, 'not the approved immutable artifact');
    assert.match(run(dir, {}, '--full', '--payloads-only', '--reuse-base', corrupt),
      /does not match the committed Ubuntu\/Node\/size\/SHA-256/);
  } finally {
    rmSync(dir, { force: true, recursive: true });
  }
});
