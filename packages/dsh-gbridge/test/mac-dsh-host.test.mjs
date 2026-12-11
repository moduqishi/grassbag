import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import {
  buildGrassBagPatchYaml,
  extractDshWebUrlFromLine,
  parseCliArgs,
  profileHasGbridgeEntry,
} from '../scripts/mac-dsh-host.mjs';

test('parseCliArgs parses flags and key-value pairs cleanly', () => {
  const parsed = parseCliArgs([
    '--mode',
    'desktop',
    '--app-resources',
    '/Applications/DeepSeek Harness.app/Contents/Resources',
    '--port',
    '0',
    '--verbose',
  ]);
  assert.equal(parsed.mode, 'desktop');
  assert.equal(parsed['app-resources'], '/Applications/DeepSeek Harness.app/Contents/Resources');
  assert.equal(parsed.port, '0');
  assert.equal(parsed.verbose, 'true');
});

test('buildGrassBagPatchYaml disables stale gbridge when requested and inserts bundled path', () => {
  const withDisable = buildGrassBagPatchYaml('/tmp/dsh-gbridge/lib/index.js', {
    disableExistingGbridge: true,
  });
  assert.match(withDisable, /- id: gbridge\n  disabled: true/);
  assert.match(withDisable, /id: grassbag-managed-gbridge/);
  assert.match(withDisable, /name: ".*\/dsh-gbridge\/lib\/index\.js"/);

  const withoutDisable = buildGrassBagPatchYaml('/tmp/dsh-gbridge/lib/index.js', {
    disableExistingGbridge: false,
  });
  assert.doesNotMatch(withoutDisable, /- id: gbridge\n  disabled: true/);
  assert.match(withoutDisable, /id: grassbag-managed-gbridge/);
});

test('extractDshWebUrlFromLine parses loopback HTTP/HTTPS readiness URLs', () => {
  assert.deepEqual(
    extractDshWebUrlFromLine('dsh web: http://127.0.0.1:13188/?token=abc_123'),
    { url: 'http://127.0.0.1:13188', port: 13188 },
  );
  assert.deepEqual(
    extractDshWebUrlFromLine('Listening on http://localhost:3080/'),
    { url: 'http://127.0.0.1:3080', port: 3080 },
  );
  assert.deepEqual(
    extractDshWebUrlFromLine('dsh web: https://[::1]:8443/?token=xyz'),
    { url: 'https://127.0.0.1:8443', port: 8443 },
  );
  assert.equal(extractDshWebUrlFromLine('plain info log without url'), null);
});

test('profileHasGbridgeEntry detects gbridge in package.json bundles or cordis.patch.yml', () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-mac-profile-test-'));
  try {
    const cleanDir = join(dir, 'clean');
    mkdirSync(cleanDir);
    writeFileSync(
      join(cleanDir, 'package.json'),
      JSON.stringify({ dsh: { profile: { bundles: ['@deepseek-ai/dsh-web-app'] } } }),
    );
    assert.equal(profileHasGbridgeEntry(cleanDir), false);

    const bundledDir = join(dir, 'bundled');
    mkdirSync(bundledDir);
    writeFileSync(
      join(bundledDir, 'package.json'),
      JSON.stringify({ dsh: { profile: { bundles: ['@deepseek-ai/dsh-web-app', 'dsh-gbridge'] } } }),
    );
    assert.equal(profileHasGbridgeEntry(bundledDir), true);

    const patchDir = join(dir, 'patched');
    mkdirSync(patchDir);
    writeFileSync(join(patchDir, 'cordis.patch.yml'), '- id: gbridge\n  config: {}\n');
    assert.equal(profileHasGbridgeEntry(patchDir), true);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
