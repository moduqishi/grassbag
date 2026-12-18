import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { packGbridgePlugin, REQUIRED_TARBALL_ENTRIES } from './pack_gbridge_plugin.mjs';

const EXPECTED_CORE_RUNTIME_ENTRIES = [
  'package/lib/stream-hub.js',
  'package/lib/gateway.js',
  'package/lib/ws-server.js',
  'package/lib/normalizer.js',
  'package/lib/workspace-search.js',
  'package/lib/domains/chat.js',
  'package/lib/domains/meta.js',
  'package/lib/domains/system.js',
  'package/lib/domains/workspace.js',
];

test('packGbridgePlugin builds verified zero-bloat dsh-gbridge.tgz for GitHub Releases', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gbridge-pack-test-'));
  const outPath = path.join(dir, 'dsh-gbridge.tgz');
  try {
    const res = packGbridgePlugin({ outPath });
    assert.equal(res.fileName, 'dsh-gbridge.tgz');
    assert.ok(fs.existsSync(outPath));
    assert.ok(res.bytes > 5000 && res.bytes < 512 * 1024, `unexpected tarball size: ${res.bytes}`);
    assert.match(res.sha256, /^[0-9a-f]{64}$/);
    assert.ok(res.entriesCount >= REQUIRED_TARBALL_ENTRIES.length);
    assert.ok(
      REQUIRED_TARBALL_ENTRIES.includes('package/skills/grassbag-miniapp-builder/SKILL.md'),
      'REQUIRED_TARBALL_ENTRIES must include package/skills/grassbag-miniapp-builder/SKILL.md',
    );
    const entries = new Set(
      execFileSync('tar', ['-tzf', outPath], { encoding: 'utf8' })
        .split(/\r?\n/)
        .filter(Boolean),
    );
    assert.ok(
      entries.has('package/skills/grassbag-miniapp-builder/SKILL.md'),
      'dsh-gbridge.tgz must include package/skills/grassbag-miniapp-builder/SKILL.md',
    );
    for (const coreEntry of EXPECTED_CORE_RUNTIME_ENTRIES) {
      assert.ok(
        REQUIRED_TARBALL_ENTRIES.includes(coreEntry),
        `REQUIRED_TARBALL_ENTRIES must include ${coreEntry}`,
      );
      assert.ok(entries.has(coreEntry), `dsh-gbridge.tgz must include ${coreEntry}`);
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('packGbridgePlugin default output survives temp cleanup when outPath is omitted', () => {
  const res = packGbridgePlugin();
  try {
    assert.equal(res.fileName, 'dsh-gbridge.tgz');
    assert.equal(fs.existsSync(res.outPath), true, `default outPath must exist after return: ${res.outPath}`);
    assert.equal(fs.statSync(res.outPath).size, res.bytes);
    const actualSha = crypto.createHash('sha256').update(fs.readFileSync(res.outPath)).digest('hex');
    assert.equal(actualSha, res.sha256);
  } finally {
    fs.rmSync(path.dirname(res.outPath), { recursive: true, force: true });
  }
});
