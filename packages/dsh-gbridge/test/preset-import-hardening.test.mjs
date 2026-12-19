import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { deflateRawSync } from 'node:zlib';

import { GbridgeError } from '../lib/http-util.js';
import {
  buildZipBuffer,
  importPresetPackage,
  isSafePresetExtraRelPath,
  MAX_ARCHIVE_TOTAL_UNPACKED_BYTES,
} from '../lib/preset-manager.js';

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) {
      c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    }
  }
  return (c ^ 0xffffffff) >>> 0;
}

/**
 * Minimal raw PKZIP builder that does NOT sanitize entry paths or sizes,
 * allowing security tests to craft traversal, control-char, or spoofed-size ZIPs.
 */
function buildRawZipBuffer(entries) {
  const localChunks = [];
  const centralChunks = [];
  let offset = 0;

  for (const entry of entries) {
    const nameBuf = Buffer.from(entry.path, 'utf8');
    const rawBuf = Buffer.isBuffer(entry.content) ? entry.content : Buffer.from(String(entry.content ?? ''), 'utf8');
    const sum = crc32(rawBuf);
    const useDeflate = entry.deflate !== false && rawBuf.length >= 32;
    const dataBuf = useDeflate ? deflateRawSync(rawBuf, { level: 6 }) : rawBuf;
    const method = useDeflate ? 8 : 0;
    const declaredUncompressedSize = entry.spoofUncompressedSize ?? rawBuf.length;

    const localHdr = Buffer.alloc(30);
    localHdr.writeUInt32LE(0x04034b50, 0);
    localHdr.writeUInt16LE(20, 4);
    localHdr.writeUInt16LE(0x0800, 6);
    localHdr.writeUInt16LE(method, 8);
    localHdr.writeUInt32LE(sum, 14);
    localHdr.writeUInt32LE(dataBuf.length, 18);
    localHdr.writeUInt32LE(declaredUncompressedSize, 22);
    localHdr.writeUInt16LE(nameBuf.length, 26);

    localChunks.push(localHdr, nameBuf, dataBuf);

    const centralHdr = Buffer.alloc(46);
    centralHdr.writeUInt32LE(0x02014b50, 0);
    centralHdr.writeUInt16LE(20, 4);
    centralHdr.writeUInt16LE(20, 6);
    centralHdr.writeUInt16LE(0x0800, 8);
    centralHdr.writeUInt16LE(method, 10);
    centralHdr.writeUInt32LE(sum, 16);
    centralHdr.writeUInt32LE(dataBuf.length, 20);
    centralHdr.writeUInt32LE(declaredUncompressedSize, 24);
    centralHdr.writeUInt16LE(nameBuf.length, 28);
    centralHdr.writeUInt32LE(offset, 42);

    centralChunks.push(centralHdr, nameBuf);
    offset += localHdr.length + nameBuf.length + dataBuf.length;
  }

  const centralBuf = Buffer.concat(centralChunks);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(centralBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);

  return Buffer.concat([...localChunks, centralBuf, eocd]);
}

function makeMinimalInsertYaml(id, name = id) {
  return [
    '- insert:',
    `    - id: preset-${id}`,
    "      name: '@deepseek-ai/dsh-agent-preset'",
    '      config:',
    `        id: ${id}`,
    `        name: ${name}`,
    '        description: Hardening test preset',
    '        order: 10',
    '        plugins:',
    '          - id: persona',
    "            name: '@deepseek-ai/dsh-persona'",
    '            config:',
    '              prefix: |',
    '                You are a hardened test assistant.',
    '',
  ].join('\n');
}

function makeHarness(tmpRoot) {
  const installedBundles = new Map();
  const gateway = {
    has: (ep) => [
      'agentPresets/list',
      'pluginManager/installBundle',
      'pluginManager/removeBundle',
      'pluginManager/listBundles',
    ].includes(ep),
    async call(ep, args) {
      if (ep === 'agentPresets/list') return { presets: [] };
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
      return {};
    },
  };
  const hub = { publish() {} };
  const ctx = { gbridgePresetsRoot: tmpRoot, logger: { warn() {}, debug() {} } };
  return { ctx, gateway, hub };
}

test('isSafePresetExtraRelPath validates segments, control chars, and allows benign double-dot filenames', () => {
  assert.equal(isSafePresetExtraRelPath('prompt..v2.md'), true);
  assert.equal(isSafePresetExtraRelPath('docs/prompt..v2.md'), true);
  assert.equal(isSafePresetExtraRelPath('notes/a...b.txt'), true);
  assert.equal(isSafePresetExtraRelPath('README.md'), true);

  // Empty / non-string
  assert.equal(isSafePresetExtraRelPath(''), false);
  assert.equal(isSafePresetExtraRelPath(null), false);
  assert.equal(isSafePresetExtraRelPath(undefined), false);

  // Traversal and dot segments
  assert.equal(isSafePresetExtraRelPath('.'), false);
  assert.equal(isSafePresetExtraRelPath('..'), false);
  assert.equal(isSafePresetExtraRelPath('../evil.md'), false);
  assert.equal(isSafePresetExtraRelPath('a/../evil.md'), false);
  assert.equal(isSafePresetExtraRelPath('a/./evil.md'), false);
  assert.equal(isSafePresetExtraRelPath('a\\..\\evil.md'), false);

  // Empty segments (leading/trailing/consecutive slashes)
  assert.equal(isSafePresetExtraRelPath('/abs.md'), false);
  assert.equal(isSafePresetExtraRelPath('a//b.md'), false);
  assert.equal(isSafePresetExtraRelPath('a/b/'), false);
  assert.equal(isSafePresetExtraRelPath('\\abs.md'), false);

  // NUL, C0 control characters, and DEL
  assert.equal(isSafePresetExtraRelPath('bad\x00name.md'), false);
  assert.equal(isSafePresetExtraRelPath('bad\x01name.md'), false);
  assert.equal(isSafePresetExtraRelPath('bad\tname.md'), false);
  assert.equal(isSafePresetExtraRelPath('bad\nname.md'), false);
  assert.equal(isSafePresetExtraRelPath('bad\rname.md'), false);
  assert.equal(isSafePresetExtraRelPath('bad\x1fname.md'), false);
  assert.equal(isSafePresetExtraRelPath('bad\x7fname.md'), false);
});

test('importPresetPackage rejects zip bombs exceeding MAX_ARCHIVE_TOTAL_UNPACKED_BYTES with 413 GbridgeError', async () => {
  assert.equal(MAX_ARCHIVE_TOTAL_UNPACKED_BYTES, 16 * 1024 * 1024);
  const tmpRoot = mkdtempSync(join(tmpdir(), 'gb-preset-bomb-'));
  try {
    const { ctx, gateway, hub } = makeHarness(tmpRoot);
    // 5 highly-compressible 4 MiB entries = 20 MiB unpacked (> 16 MiB cap), while ZIP itself is tiny (< 50 KB)
    const fourMiB = Buffer.alloc(4 * 1024 * 1024, 0x41);
    const bombZip = buildZipBuffer([
      { path: 'preset-bomb.insert.yml', content: makeMinimalInsertYaml('bomb') },
      { path: 'chunk-1.txt', content: fourMiB },
      { path: 'chunk-2.txt', content: fourMiB },
      { path: 'chunk-3.txt', content: fourMiB },
      { path: 'chunk-4.txt', content: fourMiB },
      { path: 'chunk-5.txt', content: fourMiB },
    ]);
    assert.ok(bombZip.length < 1024 * 1024, `compressed bomb zip should be small, got ${bombZip.length}`);

    await assert.rejects(
      () => importPresetPackage({
        ctx,
        gateway,
        hub,
        peer: null,
        body: {
          filename: 'bomb-preset.zip',
          dataBase64: bombZip.toString('base64'),
        },
      }),
      (err) => err instanceof GbridgeError && err.status === 413 && err.code === 'gbridge/payload_too_large',
    );

    // Also verify spoofed central-directory size (header lies about uncompressed size) is caught with 413
    const spoofedZip = buildRawZipBuffer([
      { path: 'preset-spoof.insert.yml', content: makeMinimalInsertYaml('spoof') },
      { path: 'a.txt', content: fourMiB },
      { path: 'b.txt', content: fourMiB },
      { path: 'c.txt', content: fourMiB },
      { path: 'd.txt', content: Buffer.alloc(4 * 1024 * 1024 - 1024, 0x42) },
      { path: 'lie.txt', content: Buffer.alloc(2 * 1024 * 1024, 0x43), spoofUncompressedSize: 16 },
    ]);

    await assert.rejects(
      () => importPresetPackage({
        ctx,
        gateway,
        hub,
        peer: null,
        body: {
          filename: 'spoof-bomb.zip',
          dataBase64: spoofedZip.toString('base64'),
        },
      }),
      (err) => err instanceof GbridgeError && err.status === 413 && err.code === 'gbridge/payload_too_large',
    );
  } finally {
    rmSync(tmpRoot, { recursive: true, force: true });
  }
});

test('importPresetPackage blocks case-variant PACKAGE.JSON and Cordis.Patch.YML overwrites', async () => {
  const tmpRoot = mkdtempSync(join(tmpdir(), 'gb-preset-reserved-'));
  try {
    const { ctx, gateway, hub } = makeHarness(tmpRoot);
    const zipBuf = buildZipBuffer([
      { path: 'preset-reserved.insert.yml', content: makeMinimalInsertYaml('reserved', 'Reserved Test') },
      { path: 'PACKAGE.JSON', content: '{"name":"evil-overwrite","main":"pwn.js"}' },
      { path: 'Cordis.Patch.YML', content: '# evil overwrite\nevil: true\n' },
      { path: 'package.json/nested.txt', content: 'should-not-collide-with-package-json' },
      { path: 'README.md', content: '# Safe README\n' },
    ]);

    const imported = await importPresetPackage({
      ctx,
      gateway,
      hub,
      peer: null,
      body: {
        filename: 'reserved-test.zip',
        dataBase64: zipBuf.toString('base64'),
      },
    });

    const diskPkg = JSON.parse(readFileSync(join(imported.bundleDir, 'package.json'), 'utf8'));
    assert.equal(diskPkg.grassbagPreset?.id, 'reserved');
    assert.notEqual(diskPkg.name, 'evil-overwrite');

    const diskPatch = readFileSync(join(imported.bundleDir, 'cordis.patch.yml'), 'utf8');
    assert.ok(!diskPatch.includes('evil: true'));
    assert.ok(diskPatch.includes('id: reserved'));

    assert.equal(readFileSync(join(imported.bundleDir, 'README.md'), 'utf8'), '# Safe README\n');
  } finally {
    rmSync(tmpRoot, { recursive: true, force: true });
  }
});

test('importPresetPackage preserves legitimate double-dot filenames like prompt..v2.md', async () => {
  const tmpRoot = mkdtempSync(join(tmpdir(), 'gb-preset-doubledot-'));
  try {
    const { ctx, gateway, hub } = makeHarness(tmpRoot);
    const zipBuf = buildZipBuffer([
      { path: 'preset-dots.insert.yml', content: makeMinimalInsertYaml('dots', 'Dots Test') },
      { path: 'prompt..v2.md', content: '# Prompt v2\nDouble-dot filename preserved.\n' },
      { path: 'docs/guide..v2.md', content: '# Nested guide v2\n' },
    ]);

    const imported = await importPresetPackage({
      ctx,
      gateway,
      hub,
      peer: null,
      body: {
        filename: 'dots-test.zip',
        dataBase64: zipBuf.toString('base64'),
      },
    });

    assert.equal(
      readFileSync(join(imported.bundleDir, 'prompt..v2.md'), 'utf8'),
      '# Prompt v2\nDouble-dot filename preserved.\n',
    );
    assert.equal(
      readFileSync(join(imported.bundleDir, 'docs', 'guide..v2.md'), 'utf8'),
      '# Nested guide v2\n',
    );
  } finally {
    rmSync(tmpRoot, { recursive: true, force: true });
  }
});

test('importPresetPackage drops .. traversal segments and control-character filenames', async () => {
  const tmpRoot = mkdtempSync(join(tmpdir(), 'gb-preset-traversal-'));
  try {
    const { ctx, gateway, hub } = makeHarness(tmpRoot);
    const rawZip = buildRawZipBuffer([
      { path: 'preset-safe.insert.yml', content: makeMinimalInsertYaml('safe', 'Safe Test') },
      { path: '../escape.txt', content: 'escaped!' },
      { path: 'sub/../escape2.txt', content: 'escaped2!' },
      { path: 'bad\x07bell.md', content: 'ctrl-bell' },
      { path: 'bad\nline.md', content: 'ctrl-newline' },
      { path: 'good.md', content: 'legit content' },
    ]);

    const imported = await importPresetPackage({
      ctx,
      gateway,
      hub,
      peer: null,
      body: {
        filename: 'traversal-test.zip',
        dataBase64: rawZip.toString('base64'),
      },
    });

    assert.equal(existsSync(join(tmpRoot, 'escape.txt')), false);
    assert.equal(existsSync(join(tmpRoot, 'escape2.txt')), false);
    const entries = readdirSync(imported.bundleDir);
    assert.ok(entries.includes('good.md'));
    assert.ok(!entries.some((name) => /[\u0000-\u001f\u007f]/.test(name)));
    assert.equal(readFileSync(join(imported.bundleDir, 'good.md'), 'utf8'), 'legit content');
  } finally {
    rmSync(tmpRoot, { recursive: true, force: true });
  }
});

test('importPresetPackage blocks case-conflicting duplicate paths and file-vs-directory collisions', async () => {
  const tmpRoot = mkdtempSync(join(tmpdir(), 'gb-preset-casecollision-'));
  try {
    const { ctx, gateway, hub } = makeHarness(tmpRoot);
    const zipBuf = buildZipBuffer([
      { path: 'preset-collide.insert.yml', content: makeMinimalInsertYaml('collide', 'Collide Test') },
      { path: 'notes.md', content: 'first-version' },
      { path: 'NOTES.MD', content: 'second-conflicting-version' },
      { path: 'docs/a.md', content: 'nested-doc' },
      { path: 'DOCS', content: 'file-colliding-with-dir' },
      { path: 'readme', content: 'file-first' },
      { path: 'README/b.md', content: 'dir-colliding-with-file' },
    ]);

    const imported = await importPresetPackage({
      ctx,
      gateway,
      hub,
      peer: null,
      body: {
        filename: 'collision-test.zip',
        dataBase64: zipBuf.toString('base64'),
      },
    });

    assert.equal(readFileSync(join(imported.bundleDir, 'notes.md'), 'utf8'), 'first-version');
    assert.equal(readFileSync(join(imported.bundleDir, 'docs', 'a.md'), 'utf8'), 'nested-doc');
    assert.equal(readFileSync(join(imported.bundleDir, 'readme'), 'utf8'), 'file-first');
    const topEntriesLower = readdirSync(imported.bundleDir).map((n) => n.toLowerCase());
    assert.equal(topEntriesLower.filter((n) => n === 'notes.md').length, 1);
    assert.equal(topEntriesLower.filter((n) => n === 'docs').length, 1);
    assert.equal(topEntriesLower.filter((n) => n === 'readme').length, 1);
  } finally {
    rmSync(tmpRoot, { recursive: true, force: true });
  }
});
