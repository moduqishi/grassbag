import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const SCRIPT_PATH = fileURLToPath(new URL('../runtime/scripts/build-ios-runtime-bundle.sh', import.meta.url));

function sha256Bytes(buf) {
  return crypto.createHash('sha256').update(buf).digest('hex');
}

function extractReproducibleTarGzFunction(scriptText) {
  const start = scriptText.indexOf('create_reproducible_tar_gz() {');
  assert.ok(start >= 0, 'create_reproducible_tar_gz() must exist in build-ios-runtime-bundle.sh');
  const endMarker = '\nPY\n}';
  const end = scriptText.indexOf(endMarker, start);
  assert.ok(end > start, 'create_reproducible_tar_gz() closing block not found');
  return scriptText.slice(start, end + endMarker.length);
}

test('build-ios-runtime-bundle.sh pins the exact official Alpine 3.21.3 aarch64 minirootfs SHA-256', () => {
  const script = fs.readFileSync(SCRIPT_PATH, 'utf8');
  assert.match(
    script,
    /ALPINE_PINNED_3_21_3_SHA256="ead8a4b37867bd19e7417dd078748e2312c0aea364403d96758d63ea8ff261ea"/,
    'Alpine 3.21.3 aarch64 SHA-256 must match official dl-cdn.alpinelinux.org digest',
  );
});

test('create_reproducible_tar_gz is bit-for-bit deterministic across distinct mtimes and preserves symlinks, hardlinks and long UTF-8 paths', () => {
  const script = fs.readFileSync(SCRIPT_PATH, 'utf8');
  const fnSource = extractReproducibleTarGzFunction(script);

  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'grassbag-ios-repro-'));
  try {
    const buildFixture = (name, mtimeSec) => {
      const dir = path.join(root, name);
      const binDir = path.join(dir, 'data', 'bin');
      const longDir = path.join(
        dir,
        'node_modules',
        '@deepseek-ai',
        'deep-nested-directory-segment-for-pax-verification-0123456789',
        '中文路径目录_确保超过一百字节触发PAX扩展头',
      );
      fs.mkdirSync(binDir, { recursive: true });
      fs.mkdirSync(longDir, { recursive: true });

      const busybox = path.join(binDir, 'busybox');
      fs.writeFileSync(busybox, '#!/bin/sh\necho ok\n', { mode: 0o755 });
      fs.linkSync(busybox, path.join(binDir, 'sh'));
      fs.symlinkSync('busybox', path.join(binDir, 'ash'));

      const longFile = path.join(longDir, 'manifest.json');
      fs.writeFileSync(longFile, '{"ok":true}\n', { mode: 0o644 });

      fs.writeFileSync(path.join(dir, '.arch'), 'aarch64\n', { mode: 0o644 });

      const ts = new Date(mtimeSec * 1000);
      for (const p of [busybox, longFile, path.join(dir, '.arch'), binDir, longDir, dir]) {
        fs.utimesSync(p, ts, ts);
      }
      return dir;
    };

    const srcA = buildFixture('stage-a', 1_700_000_001);
    const srcB = buildFixture('stage-b', 1_760_000_999);
    const outA = path.join(root, 'a.gbag');
    const outB = path.join(root, 'b.gbag');

    for (const [src, out] of [[srcA, outA], [srcB, outB]]) {
      const res = spawnSync(
        'bash',
        ['-euo', 'pipefail', '-c', `${fnSource}\ncreate_reproducible_tar_gz "$1" "$2"`, '_', src, out],
        { encoding: 'utf8', timeout: 15000 },
      );
      assert.ifError(res.error);
      assert.equal(res.status, 0, res.stdout + res.stderr);
    }

    const bytesA = fs.readFileSync(outA);
    const bytesB = fs.readFileSync(outB);
    assert.equal(bytesA.length, bytesB.length, 'reproducible archives must have identical byte size');
    assert.equal(sha256Bytes(bytesA), sha256Bytes(bytesB), 'reproducible archives must have identical SHA-256');
    assert.equal(bytesA[0], 0x1f, 'gzip magic byte 0');
    assert.equal(bytesA[1], 0x8b, 'gzip magic byte 1');
    assert.deepEqual([...bytesA.subarray(4, 8)], [0, 0, 0, 0], 'gzip header mtime must be zeroed');

    // Verify archive entries include hardlink, symlink, and long UTF-8 path via Python tarfile
    const inspect = spawnSync(
      'python3',
      [
        '-B',
        '-c',
        `import json, sys, tarfile
with tarfile.open(sys.argv[1], 'r:gz') as tf:
    items = [
        {
            'name': m.name,
            'type': m.type.decode('ascii', errors='replace'),
            'linkname': m.linkname,
            'uid': m.uid,
            'gid': m.gid,
            'mtime': m.mtime,
            'mode': m.mode,
        }
        for m in tf.getmembers()
    ]
print(json.dumps(items, ensure_ascii=False))`,
        outA,
      ],
      { encoding: 'utf8', timeout: 10000 },
    );
    assert.equal(inspect.status, 0, inspect.stderr);
    const members = JSON.parse(inspect.stdout);
    const byName = new Map(members.map((m) => [m.name, m]));

    assert.equal(byName.get('data/bin/busybox')?.type, '0');
    assert.equal(byName.get('data/bin/busybox')?.mode, 0o755);
    assert.equal(byName.get('data/bin/sh')?.type, '1', 'hardlink must be deduplicated deterministically');
    assert.equal(byName.get('data/bin/sh')?.linkname, 'data/bin/busybox');
    assert.equal(byName.get('data/bin/ash')?.type, '2', 'relative symlink preserved');
    assert.equal(byName.get('data/bin/ash')?.linkname, 'busybox');
    assert.ok(
      members.some((m) => m.name.includes('中文路径目录_确保超过一百字节触发PAX扩展头/manifest.json')),
      'long UTF-8 PAX path preserved',
    );
    for (const m of members) {
      assert.equal(m.uid, 0);
      assert.equal(m.gid, 0);
      assert.equal(m.mtime, 1735689600);
    }
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('build-ios-runtime-bundle.sh enforces umask 022 and normalizes overlay permissions before fakefsify', () => {
  const script = fs.readFileSync(SCRIPT_PATH, 'utf8');
  assert.match(script, /^umask 022$/m, 'script must enforce umask 022 at startup');
  assert.match(
    script,
    /find "\$OVERLAY_DIR" -type d -exec chmod 0755 \{\} \+/,
    'overlay directories must be normalized to 0755 before fakefsify.py',
  );
  assert.match(
    script,
    /find "\$OVERLAY_DIR" -type f ! -perm -0100 -exec chmod 0644 \{\} \+/,
    'non-executable overlay files must be normalized to 0644 before fakefsify.py',
  );
});

test('create_reproducible_tar_gz is bit-for-bit identical under umask 0022 vs umask 0002 (group-writable non-root files)', () => {
  const script = fs.readFileSync(SCRIPT_PATH, 'utf8');
  const fnSource = extractReproducibleTarGzFunction(script);

  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'grassbag-ios-umask-repro-'));
  try {
    const out022 = path.join(root, 'u022.gbag');
    const out002 = path.join(root, 'u002.gbag');

    for (const [mask, out, sub] of [
      ['0022', out022, 'stage-022'],
      ['0002', out002, 'stage-002'],
    ]) {
      const stageDir = path.join(root, sub);
      const cmd = `
        umask ${mask}
        mkdir -p "$1/etc/profile.d" "$1/usr/local/bin"
        printf 'nameserver 8.8.8.8\\n' > "$1/etc/resolv.conf"
        printf '#!/bin/sh\\necho ok\\n' > "$1/usr/local/bin/node"
        chmod +x "$1/usr/local/bin/node"
        ${fnSource}
        create_reproducible_tar_gz "$1" "$2"
      `;
      const res = spawnSync('bash', ['-euo', 'pipefail', '-c', cmd, '_', stageDir, out], {
        encoding: 'utf8',
        timeout: 15000,
      });
      assert.ifError(res.error);
      assert.equal(res.status, 0, res.stdout + res.stderr);
    }

    const bytes022 = fs.readFileSync(out022);
    const bytes002 = fs.readFileSync(out002);
    assert.equal(bytes022.length, bytes002.length, 'umask 0022 vs 0002 byte sizes must match');
    assert.equal(sha256Bytes(bytes022), sha256Bytes(bytes002), 'umask 0022 vs 0002 SHA-256 must match');
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('build-ios-runtime-bundle.sh appends fallback PATH entries without shadowing CI-pinned Node/npm toolchains', () => {
  const script = fs.readFileSync(SCRIPT_PATH, 'utf8');
  assert.doesNotMatch(
    script,
    /^export PATH="\/opt\/homebrew\/bin:\/usr\/local\/bin:\$PATH"$/m,
    'must not prepend /usr/local/bin ahead of caller/CI PATH (shadows actions/setup-node on ubuntu-24.04)',
  );
  assert.match(
    script,
    /^export PATH="\$\{PATH:\+\$PATH:\}\/opt\/homebrew\/bin:\/usr\/local\/bin"$/m,
    'must append fallback tool directories after existing PATH',
  );

  // Extract the exact PATH export line and verify a caller-pinned toolchain beats /usr/local/bin.
  const pathLine = script.match(/^export PATH=.*$/m)?.[0];
  assert.ok(pathLine, 'export PATH line must exist');
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'grassbag-ios-path-repro-'));
  try {
    const pinnedDir = path.join(root, 'hostedtoolcache-node24');
    fs.mkdirSync(pinnedDir, { recursive: true });
    const fakeNode = path.join(pinnedDir, 'node');
    fs.writeFileSync(fakeNode, '#!/bin/sh\necho pinned-v24.24.0\n', { mode: 0o755 });

    const res = spawnSync(
      'bash',
      ['-euo', 'pipefail', '-c', `${pathLine}\ncommand -v node\nnode --version`],
      {
        encoding: 'utf8',
        env: { ...process.env, PATH: `${pinnedDir}:/usr/local/bin:/usr/bin:/bin` },
        timeout: 10000,
      },
    );
    assert.ifError(res.error);
    assert.equal(res.status, 0, res.stdout + res.stderr);
    const lines = res.stdout.trim().split('\n');
    assert.equal(lines[0], fakeNode, 'caller-pinned node must not be shadowed by /usr/local/bin');
    assert.equal(lines[1], 'pinned-v24.24.0');
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('build-ios-runtime-bundle.sh engine staging cleanup eliminates npm-version and cross-arch optional package drift', () => {
  const script = fs.readFileSync(SCRIPT_PATH, 'utf8');
  const fnSource = extractReproducibleTarGzFunction(script);

  const cleanupStart = script.indexOf('  rm -rf \\\n    "$ENGINE_STAGE/node_modules/.package-lock.json"');
  assert.ok(cleanupStart >= 0, 'engine staging rm -rf block must strip node_modules/.package-lock.json');
  const cleanupEnd = script.indexOf('\n\n  find "$ENGINE_STAGE/node_modules"', cleanupStart);
  assert.ok(cleanupEnd > cleanupStart, 'engine staging cleanup block boundary not found');
  const cleanupBlock = script.slice(cleanupStart, cleanupEnd);

  assert.match(cleanupBlock, /@deepseek-ai\/libreoffice-kit-"\*/);
  assert.match(cleanupBlock, /@deepseek-ai\/node-addon-system-"\*/);
  assert.match(cleanupBlock, /@emnapi/);
  assert.match(cleanupBlock, /@koromix/);

  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'grassbag-ios-crossarch-repro-'));
  try {
    const outAmd64Npm10 = path.join(root, 'amd64-npm10.gbag');
    const outArm64Npm11 = path.join(root, 'arm64-npm11.gbag');

    // Stage A: simulates linux/amd64 + npm 10.9.9 (writes extra @emnapi/runtime + x64 native dirs + different .package-lock.json)
    const stageA = path.join(root, 'stage-amd64-npm10');
    // Stage B: simulates linux/arm64 + npm 11.21.3 (arm64 native dirs + different .package-lock.json)
    const stageB = path.join(root, 'stage-arm64-npm11');

    for (const [stage, cfg] of [
      [
        stageA,
        {
          lockBody: '{"name":"dsh","lockfileVersion":3,"packages":{"node_modules/@emnapi/runtime":{"version":"1.11.3"}}}\n',
          extraDirs: [
            'node_modules/@emnapi/runtime/dist',
            'node_modules/@deepseek-ai/libreoffice-kit-linux-x64-glibc/bin',
            'node_modules/@deepseek-ai/node-addon-system-linux-x64',
            'node_modules/@koromix/koffi-linux-x64',
            'node_modules/@deepseek-ai/dsh-cua-windows/lib',
          ],
          out: outAmd64Npm10,
        },
      ],
      [
        stageB,
        {
          lockBody: '{"name":"dsh","lockfileVersion":3,"packages":{}}\n',
          extraDirs: [
            'node_modules/@deepseek-ai/libreoffice-kit-linux-arm64-glibc/bin',
            'node_modules/@deepseek-ai/node-addon-system-linux-arm64',
            'node_modules/@koromix/koffi-linux-arm64',
          ],
          out: outArm64Npm11,
        },
      ],
    ]) {
      const coreDir = path.join(stage, 'node_modules', '@deepseek-ai', 'dsh');
      const loCoreDir = path.join(stage, 'node_modules', '@deepseek-ai', 'libreoffice-kit');
      fs.mkdirSync(coreDir, { recursive: true });
      fs.mkdirSync(loCoreDir, { recursive: true });
      fs.writeFileSync(path.join(stage, 'package.json'), '{"name":"dsh-linux-arm64"}\n');
      fs.writeFileSync(path.join(coreDir, 'index.js'), 'export const ok = true;\n');
      fs.writeFileSync(path.join(loCoreDir, 'package.json'), '{"name":"@deepseek-ai/libreoffice-kit"}\n');
      fs.writeFileSync(path.join(stage, 'node_modules', '.package-lock.json'), cfg.lockBody);
      for (const rel of cfg.extraDirs) {
        const dir = path.join(stage, rel);
        fs.mkdirSync(dir, { recursive: true });
        fs.writeFileSync(path.join(dir, 'payload.bin'), `host-specific-${rel}\n`);
      }

      const cmd = `
        ENGINE_STAGE="$1"
        ${cleanupBlock}
        ${fnSource}
        create_reproducible_tar_gz "$ENGINE_STAGE" "$2"
      `;
      const res = spawnSync('bash', ['-euo', 'pipefail', '-c', cmd, '_', stage, cfg.out], {
        encoding: 'utf8',
        timeout: 15000,
      });
      assert.ifError(res.error);
      assert.equal(res.status, 0, res.stdout + res.stderr);
    }

    const bytesA = fs.readFileSync(outAmd64Npm10);
    const bytesB = fs.readFileSync(outArm64Npm11);
    assert.equal(bytesA.length, bytesB.length, 'cross-arch & cross-npm engine archives must have identical byte size');
    assert.equal(sha256Bytes(bytesA), sha256Bytes(bytesB), 'cross-arch & cross-npm engine archives must have identical SHA-256');
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('build-ios-runtime-bundle.sh --thin filters retired ghfast.top and includes gh-proxy.org + direct GitHub fallback', () => {
  const outDir = fs.mkdtempSync(path.join(os.tmpdir(), 'grassbag-ios-thin-'));
  try {
    const res = spawnSync('bash', [SCRIPT_PATH, '--thin', '--out', outDir], {
      encoding: 'utf8',
      timeout: 20000,
    });
    assert.ifError(res.error);
    assert.equal(res.status, 0, res.stdout + res.stderr);
    const manifest = JSON.parse(fs.readFileSync(path.join(outDir, 'runtime-manifest.json'), 'utf8'));
    assert.ok(!JSON.stringify(manifest).includes('ghfast.top'), 'retired ghfast.top must be excluded');
    assert.deepEqual(manifest.mirrorPrefixes, ['https://gh-proxy.com/', 'https://gh-proxy.org/']);
    for (const key of ['baseRootfs', 'engineInit']) {
      const urls = manifest.artifacts[key].urls;
      assert.ok(urls.some((u) => u.startsWith('https://gh-proxy.com/')));
      assert.ok(urls.some((u) => u.startsWith('https://gh-proxy.org/')));
      assert.ok(urls.at(-1).startsWith('https://github.com/'));
    }
  } finally {
    fs.rmSync(outDir, { recursive: true, force: true });
  }
});
