import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import {
  packGbridgePlugin,
  REQUIRED_TARBALL_ENTRIES,
  validateTarballEntries,
} from './pack_gbridge_plugin.mjs';

const TARBALL_BUDGET_LIMIT_BYTES = 512 * 1024;
const TARBALL_TRIMMED_MAX_BYTES = 445_000;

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
  'package/lib/miniapp-tools.js',
  'package/lib/miniapp-validator.js',
  'package/lib/miniapp-scaffold.js',
  'package/lib/miniapp-packager.js',
];

test('packGbridgePlugin builds verified zero-bloat dsh-gbridge.tgz for GitHub Releases', (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gbridge-pack-test-'));
  const outPath = path.join(dir, 'dsh-gbridge.tgz');
  try {
    const res = packGbridgePlugin({ outPath });
    const headroomBytes = TARBALL_BUDGET_LIMIT_BYTES - res.bytes;
    t.diagnostic(
      `dsh-gbridge.tgz size=${res.bytes} bytes (${(res.bytes / 1024).toFixed(2)} KiB), ` +
      `entries=${res.entriesCount}, headroom to 512 KiB=${headroomBytes} bytes (${(headroomBytes / 1024).toFixed(2)} KiB)`,
    );
    assert.equal(res.fileName, 'dsh-gbridge.tgz');
    assert.ok(fs.existsSync(outPath));
    assert.ok(
      res.bytes > 5000 && res.bytes <= TARBALL_TRIMMED_MAX_BYTES,
      `unexpected tarball size: ${res.bytes} bytes (expected <= ${TARBALL_TRIMMED_MAX_BYTES} bytes, headroom ${headroomBytes} bytes)`,
    );
    assert.match(res.sha256, /^[0-9a-f]{64}$/);
    assert.ok(res.entriesCount >= REQUIRED_TARBALL_ENTRIES.length);
    assert.deepEqual(
      REQUIRED_TARBALL_ENTRIES.filter((entry) => entry.startsWith('package/test/')),
      [],
      'REQUIRED_TARBALL_ENTRIES must not require any package/test/ entries',
    );
    assert.ok(
      REQUIRED_TARBALL_ENTRIES.includes('package/skills/grassbag-miniapp-builder/SKILL.md'),
      'REQUIRED_TARBALL_ENTRIES must include package/skills/grassbag-miniapp-builder/SKILL.md',
    );
    const entries = new Set(
      execFileSync('tar', ['-tzf', outPath], { encoding: 'utf8' })
        .split(/\r?\n/)
        .filter(Boolean),
    );
    assert.deepEqual(
      [...entries].filter((entry) => entry.startsWith('package/test/')),
      [],
      'dsh-gbridge.tgz must not contain any package/test/ entries',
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

test('validateTarballEntries and packGbridgePlugin reject tarballs containing package/test/ entries', () => {
  assert.throws(
    () => validateTarballEntries([...REQUIRED_TARBALL_ENTRIES, 'package/test/foo.test.mjs']),
    /package\/test\/.*foo\.test\.mjs|must not include development test files/i,
  );

  const fixtureDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gbridge-pack-reject-test-'));
  try {
    fs.mkdirSync(path.join(fixtureDir, 'test'), { recursive: true });
    fs.writeFileSync(
      path.join(fixtureDir, 'package.json'),
      JSON.stringify(
        {
          name: 'dsh-gbridge-fixture',
          version: '0.0.1',
          files: ['test/foo.test.mjs'],
        },
        null,
        2,
      ),
      'utf8',
    );
    fs.writeFileSync(path.join(fixtureDir, 'test', 'foo.test.mjs'), 'export const x = 1;\n', 'utf8');

    assert.throws(
      () => packGbridgePlugin({ pluginDir: fixtureDir }),
      /package\/test\/.*foo\.test\.mjs|must not include development test files/i,
    );
  } finally {
    fs.rmSync(fixtureDir, { recursive: true, force: true });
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
