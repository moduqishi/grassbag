import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import zlib from 'node:zlib';

import {
  DEFAULT_MAX_DEPENDENCY_DEPTH,
  DEFAULT_MAX_PACKAGES,
  DEFAULT_MAX_REDIRECTS,
  extractTarGzSafe,
  fetchWithTimeout,
  installDshIntoSlot,
  isAllowedTarballUrl,
  isValidNpmPackageName,
  parseNpmDependencySpec,
} from './ios-dsh-slot-installer.mjs';

function buildTarHeader({
  name,
  type = '0',
  size = 0,
  linkName = '',
  mode = type === '5' ? 0o755 : 0o644,
  corruptChecksum = false,
  rawChecksum = null,
}) {
  const header = Buffer.alloc(512, 0);
  header.write(name.slice(0, 100), 0, 'utf8');
  header.write(`${mode.toString(8).padStart(7, '0')}\0`, 100, 'ascii');
  header.write('0000000\0', 108, 'ascii');
  header.write('0000000\0', 116, 'ascii');
  header.write(`${size.toString(8).padStart(11, '0')}\0`, 124, 'ascii');
  header.write(`${Math.floor(1735689600).toString(8).padStart(11, '0')}\0`, 136, 'ascii');
  header.fill(0x20, 148, 156);
  header.write(type, 156, 1, 'ascii');
  if (linkName) header.write(linkName.slice(0, 100), 157, 'utf8');
  header.write('ustar\0', 257, 'ascii');
  header.write('00', 263, 'ascii');

  if (rawChecksum !== null) {
    header.write(rawChecksum, 148, 8, 'ascii');
  } else {
    let chksum = 0;
    for (let i = 0; i < 512; i += 1) chksum += header[i];
    if (corruptChecksum) chksum += 7;
    header.write(`${chksum.toString(8).padStart(6, '0')}\0 `, 148, 'ascii');
  }
  return header;
}

function buildTestTarGz(entries) {
  const blocks = [];
  for (const entry of entries) {
    const data = entry.data
      ? (Buffer.isBuffer(entry.data) ? entry.data : Buffer.from(entry.data, 'utf8'))
      : Buffer.alloc(0);
    const header = buildTarHeader({
      name: entry.name,
      type: entry.type || '0',
      size: data.length,
      linkName: entry.linkName || '',
      mode: entry.mode,
      corruptChecksum: entry.corruptChecksum,
      rawChecksum: entry.rawChecksum,
    });
    blocks.push(header);
    if (data.length > 0) {
      blocks.push(data);
      const rem = data.length % 512;
      if (rem !== 0) blocks.push(Buffer.alloc(512 - rem, 0));
    }
  }
  blocks.push(Buffer.alloc(1024, 0));
  return zlib.gzipSync(Buffer.concat(blocks));
}

function makeFakeResponse(status, body, extraHeaders = {}) {
  const buf =
    body === undefined || body === null
      ? Buffer.alloc(0)
      : Buffer.isBuffer(body)
        ? body
        : Buffer.from(typeof body === 'string' ? body : JSON.stringify(body), 'utf8');
  const headers = new Map([
    ['content-type', 'application/json'],
    ['content-length', String(buf.length)],
  ]);
  for (const [k, v] of Object.entries(extraHeaders)) {
    headers.set(k.toLowerCase(), v);
  }
  return {
    ok: status >= 200 && status < 300,
    status,
    headers,
    async arrayBuffer() {
      return buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength);
    },
    body: {
      async cancel() {},
      async *[Symbol.asyncIterator]() {
        if (buf.length > 0) yield buf;
      },
    },
  };
}

function sriSha512(buf) {
  return `sha512-${crypto.createHash('sha512').update(buf).digest('base64')}`;
}

test('hardening-1: strict npm package name & aliasName validation blocks path traversal and cleans stageDir', async () => {
  // Valid names
  for (const valid of ['@deepseek-ai/dsh', 'js-yaml', 'lodash.debounce', '@scope/pkg_1', 'a', 'JSONStream']) {
    assert.equal(isValidNpmPackageName(valid), true, `should allow valid npm package name: ${valid}`);
  }

  // Invalid / traversal names
  const invalidNames = [
    '',
    '../evil',
    '../../etc/passwd',
    'foo..bar',
    'foo/bar',
    '@scope/pkg/extra',
    '@scope/..',
    '@../pkg',
    '@scope/.hidden',
    '.hidden',
    '_internal',
    'foo\\bar',
    'foo\0bar',
    '/abs/path',
    'C:/win/path',
    '@scope/',
    '@/pkg',
    '@scope',
    'foo bar',
    'a'.repeat(215),
  ];
  for (const bad of invalidNames) {
    assert.equal(isValidNpmPackageName(bad), false, `should reject invalid npm package name: ${JSON.stringify(bad)}`);
    assert.throws(() => parseNpmDependencySpec(bad, '^1.0.0'), /拒绝非法的依赖别名/);
    assert.throws(() => parseNpmDependencySpec('safe-alias', `npm:${bad}@^1.0.0`), /拒绝非法的依赖包名/);
  }

  // End-to-end: malicious dependency key & npm: alias in packument must reject and clean up stageDir
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-h1-'));
  try {
    const cases = [
      { label: 'dep-key-traversal', dependencies: { '../../pwned-outside': '^1.0.0' } },
      { label: 'alias-target-traversal', dependencies: { 'safe-alias': 'npm:../../pwned-outside@1.0.0' } },
      { label: 'scoped-three-segments', dependencies: { '@scope/a/b': '^1.0.0' } },
      { label: 'optional-dep-traversal', optionalDependencies: { '../opt-escape': '^1.0.0' } },
    ];

    for (const item of cases) {
      const stageDir = path.join(tmp, `stage-${item.label}`);
      const fetcher = async () =>
        makeFakeResponse(200, {
          versions: {
            '0.4.0': {
              name: '@deepseek-ai/dsh',
              version: '0.4.0',
              dependencies: item.dependencies || {},
              optionalDependencies: item.optionalDependencies || {},
              dist: { tarball: 'https://reg.example.test/dsh-0.4.0.tgz', integrity: 'sha512-AAAA' },
            },
          },
        });

      await assert.rejects(
        () =>
          installDshIntoSlot({
            version: '0.4.0',
            stageDir,
            registries: ['https://reg.example.test'],
            fetcher,
          }),
        /拒绝非法的依赖/,
        `must reject malicious dependency spec for case: ${item.label}`,
      );
      assert.equal(fs.existsSync(stageDir), false, `stageDir must be cleaned up on failure (${item.label})`);
      assert.equal(fs.existsSync(path.join(tmp, 'pwned-outside')), false, 'must never write outside stageDir');
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('hardening-2: redirect: manual bounded loop blocks SSRF, HTTPS->HTTP downgrade, hop overflow, and strips cross-origin secrets', async () => {
  assert.equal(DEFAULT_MAX_REDIRECTS, 5);

  // Direct URL policy checks (SSRF private & loopback blocking)
  assert.ok(isAllowedTarballUrl('https://registry.npmjs.org/pkg.tgz', new Set()));
  const blockedUrls = [
    'https://127.0.0.1:8443/secret.tgz',
    'https://localhost/secret.tgz',
    'https://sub.localhost/secret.tgz',
    'https://[::1]/secret.tgz',
    'https://169.254.169.254/latest/meta-data',
    'https://10.0.0.1/internal.tgz',
    'https://172.16.0.1/internal.tgz',
    'https://192.168.1.10/internal.tgz',
    'https://100.64.0.1/cgnat.tgz',
    'https://0.0.0.0/zero.tgz',
    'https://[fc00::1]/ula.tgz',
    'https://[fe80::1]/linklocal.tgz',
    'https://[::ffff:127.0.0.1]/mapped-loopback.tgz',
    'https://[::ffff:169.254.169.254]/mapped-meta.tgz',
    'http://registry.npmjs.org/plain.tgz',
  ];
  for (const badUrl of blockedUrls) {
    assert.equal(isAllowedTarballUrl(badUrl, new Set()), null, `must block unsafe URL: ${badUrl}`);
  }

  // fetchWithTimeout: enforces redirect: 'manual', strips sensitive headers cross-origin, keeps same-origin
  const seenCalls = [];
  const redirectFetcher = async (url, init) => {
    assert.equal(init.redirect, 'manual', 'must always pass redirect: manual');
    seenCalls.push({ url, headers: { ...init.headers } });
    if (url === 'https://reg.example.test/start') {
      return makeFakeResponse(302, '', { location: '/same-origin' });
    }
    if (url === 'https://reg.example.test/same-origin') {
      return makeFakeResponse(307, '', { location: 'https://cdn.other.test/final.tgz' });
    }
    return makeFakeResponse(200, 'ok');
  };
  const okRes = await fetchWithTimeout(redirectFetcher, 'https://reg.example.test/start', {
    headers: {
      Authorization: 'Bearer super-secret',
      Cookie: 'sid=secret',
      'X-Api-Key': 'key-123',
      'User-Agent': 'GrassBag-Test/1.0',
    },
    timeoutMs: 5_000,
  });
  assert.equal(okRes.status, 200);
  assert.equal(seenCalls.length, 3);
  assert.equal(seenCalls[1].headers.Authorization, 'Bearer super-secret', 'same-origin keeps Authorization');
  assert.equal(seenCalls[2].headers.Authorization, undefined, 'cross-origin strips Authorization');
  assert.equal(seenCalls[2].headers.Cookie, undefined, 'cross-origin strips Cookie');
  assert.equal(seenCalls[2].headers['X-Api-Key'], undefined, 'cross-origin strips X-Api-Key');
  assert.equal(seenCalls[2].headers['User-Agent'], 'GrassBag-Test/1.0', 'cross-origin preserves safe User-Agent');

  // Reject HTTPS -> HTTP downgrade even to an explicitly allowed loopback origin
  await assert.rejects(
    () =>
      fetchWithTimeout(
        async () => makeFakeResponse(302, '', { location: 'http://127.0.0.1:18080/downgraded.tgz' }),
        'https://reg.example.test/pkg.tgz',
        {
          timeoutMs: 5_000,
          allowedLoopbackOrigins: new Set(['http://127.0.0.1:18080']),
        },
      ),
    /拒绝不安全的重定向协议降级/,
  );

  // Reject redirect chain exceeding maxRedirects (5 hops)
  let hopCount = 0;
  await assert.rejects(
    () =>
      fetchWithTimeout(
        async () => {
          hopCount += 1;
          return makeFakeResponse(302, '', { location: `https://reg.example.test/hop-${hopCount}` });
        },
        'https://reg.example.test/hop-0',
        { timeoutMs: 5_000 },
      ),
    /重定向次数超出安全上限 \(5\)/,
  );
  assert.equal(hopCount, 6);

  // End-to-end installDshIntoSlot: tarball redirect to SSRF / downgrade / too many hops cleans up stageDir
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-h2-'));
  try {
    const validTgz = buildTestTarGz([
      { name: 'package/package.json', data: JSON.stringify({ name: '@deepseek-ai/dsh', version: '0.4.1' }) },
      { name: 'package/lib/bin.js', data: 'export {};\n' },
    ]);
    const integrity = sriSha512(validTgz);

    const attackScenarios = [
      {
        label: 'ssrf-metadata',
        location: 'https://169.254.169.254/latest/meta-data/',
        expect: /拒绝不安全的重定向目标地址/,
      },
      {
        label: 'downgrade-http',
        location: 'http://reg.example.test/dsh-0.4.1.tgz',
        expect: /拒绝不安全的重定向目标地址/,
      },
      {
        label: 'loopback-unallowed',
        location: 'http://127.0.0.1:9999/secret',
        expect: /拒绝不安全的重定向目标地址/,
      },
    ];

    for (const sc of attackScenarios) {
      const stageDir = path.join(tmp, `stage-${sc.label}`);
      let ssrfReached = false;
      const fetcher = async (url, init) => {
        assert.equal(init.redirect, 'manual');
        if (url === sc.location) {
          ssrfReached = true;
          return makeFakeResponse(200, 'leaked');
        }
        if (url.endsWith('.tgz')) {
          return makeFakeResponse(302, '', { location: sc.location });
        }
        return makeFakeResponse(200, {
          versions: {
            '0.4.1': {
              name: '@deepseek-ai/dsh',
              version: '0.4.1',
              dist: { tarball: 'https://reg.example.test/dsh-0.4.1.tgz', integrity },
            },
          },
        });
      };

      await assert.rejects(
        () =>
          installDshIntoSlot({
            version: '0.4.1',
            stageDir,
            registries: ['https://reg.example.test'],
            fetcher,
          }),
        sc.expect,
        `must block redirect scenario: ${sc.label}`,
      );
      assert.equal(ssrfReached, false, `must never fetch redirect target: ${sc.location}`);
      assert.equal(fs.existsSync(stageDir), false, `stageDir must be cleaned up (${sc.label})`);
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('hardening-3: extractTarGzSafe rejects truncated trailing headers, bad USTAR checksums, and paddedSize overflow', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-h3-'));
  try {
    // 1. Non-empty truncated trailing header (< 512 bytes)
    const validEntryHeader = buildTarHeader({ name: 'package/index.js', size: 4 });
    const validEntryData = Buffer.alloc(512, 0);
    validEntryData.write('ok()\n', 0, 4, 'utf8');
    const truncatedTail = Buffer.from('package/truncated-header-bytes', 'utf8');
    const tgzTruncated = zlib.gzipSync(Buffer.concat([validEntryHeader, validEntryData, truncatedTail]));
    await assert.rejects(
      () => extractTarGzSafe(tgzTruncated, path.join(tmp, 'trunc-tail')),
      /TAR 归档末尾存在截断的非空头部/,
    );

    // 2. Corrupted USTAR header checksum
    const tgzBadChecksum = buildTestTarGz([
      { name: 'package/index.js', data: 'console.log(1);\n', corruptChecksum: true },
    ]);
    await assert.rejects(
      () => extractTarGzSafe(tgzBadChecksum, path.join(tmp, 'bad-chksum')),
      /TAR 头部校验和不匹配/,
    );

    // 3. Non-octal USTAR header checksum
    const tgzMalformedChecksum = buildTestTarGz([
      { name: 'package/index.js', data: 'console.log(1);\n', rawChecksum: 'ZZZZZZ\0 ' },
    ]);
    await assert.rejects(
      () => extractTarGzSafe(tgzMalformedChecksum, path.join(tmp, 'malformed-chksum')),
      /TAR 头部校验和格式非法/,
    );

    // 4. paddedSize exceeds tarBuf.length (data fits, but 512-byte padded block is truncated)
    const padHeader = buildTarHeader({ name: 'package/short.txt', size: 10 });
    const unpaddedData = Buffer.from('0123456789', 'utf8'); // only 10 bytes, missing 502 padding bytes
    const tgzPadOverflow = zlib.gzipSync(Buffer.concat([padHeader, unpaddedData]));
    await assert.rejects(
      () => extractTarGzSafe(tgzPadOverflow, path.join(tmp, 'pad-overflow')),
      /TAR 归档截断或条目填充长度越界/,
    );

    // 5. End-to-end installDshIntoSlot cleans up stageDir when TAR checksum fails
    const stageDir = path.join(tmp, 'stage-bad-tar');
    const badTarIntegrity = sriSha512(tgzBadChecksum);
    await assert.rejects(
      () =>
        installDshIntoSlot({
          version: '0.4.2',
          stageDir,
          registries: ['https://reg.example.test'],
          fetcher: async (url) => {
            if (url.endsWith('.tgz')) return makeFakeResponse(200, tgzBadChecksum);
            return makeFakeResponse(200, {
              versions: {
                '0.4.2': {
                  name: '@deepseek-ai/dsh',
                  version: '0.4.2',
                  dist: { tarball: 'https://reg.example.test/dsh-0.4.2.tgz', integrity: badTarIntegrity },
                },
              },
            });
          },
        }),
      /TAR 头部校验和不匹配/,
    );
    assert.equal(fs.existsSync(stageDir), false, 'stageDir must be cleaned up when TAR verification fails');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('hardening-4: deferredLinks forbids replacing non-symlink directories and blocks multi-hop symlink realpath escapes', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-h4-'));
  try {
    // 1. Refuse to replace an existing non-symlink directory with a symlink, preserving its files
    const destDirReplace = path.join(tmp, 'dir-replace');
    const tgzDirReplace = buildTestTarGz([
      { name: 'package/keepdir/important.txt', data: 'do-not-delete' },
      { name: 'package/other.js', data: 'export {};\n' },
      { name: 'package/keepdir', type: '2', linkName: 'other.js' },
    ]);
    await assert.rejects(
      () => extractTarGzSafe(tgzDirReplace, destDirReplace, { filterUnused: false }),
      /拒绝用链接替换已有非符号链接目录/,
    );
    assert.equal(
      fs.readFileSync(path.join(destDirReplace, 'keepdir', 'important.txt'), 'utf8'),
      'do-not-delete',
      'existing non-symlink directory contents must not be deleted',
    );

    // 2. Multi-hop symlink chain escape:
    //    `sub/hop -> ..` (resolves to root), then `sub/escape -> hop/../../outside`
    //    Lexically `sub/hop/../../outside` resolves to `<root>/outside`, but via OS realpath it escapes `<root>`!
    //    Test both orderings (hop before escape AND escape before hop).
    const outsideMarker = path.join(tmp, 'outside-secret.txt');
    fs.writeFileSync(outsideMarker, 'secret', 'utf8');

    const chainCases = [
      {
        label: 'hop-then-escape',
        entries: [
          { name: 'package/sub/', type: '5' },
          { name: 'package/sub/hop', type: '2', linkName: '..' },
          { name: 'package/sub/escape', type: '2', linkName: 'hop/../../outside-secret.txt' },
        ],
      },
      {
        label: 'escape-then-hop',
        entries: [
          { name: 'package/sub/', type: '5' },
          { name: 'package/sub/escape', type: '2', linkName: 'hop/../../outside-secret.txt' },
          { name: 'package/sub/hop', type: '2', linkName: '..' },
        ],
      },
    ];

    for (const sc of chainCases) {
      const destChain = path.join(tmp, `chain-${sc.label}`);
      const tgzChain = buildTestTarGz(sc.entries);
      await assert.rejects(
        () => extractTarGzSafe(tgzChain, destChain, { filterUnused: false }),
        /拒绝越界 TAR 路径/,
        `must block two-hop symlink realpath escape (${sc.label})`,
      );
      assert.equal(
        fs.existsSync(path.join(destChain, 'sub', 'escape')),
        false,
        `escaping symlink must be unlinked (${sc.label})`,
      );
    }

    // 3. Pre-existing symlink ancestor in parent directory must be rejected
    const destParentEscape = path.join(tmp, 'parent-escape');
    const externalDir = path.join(tmp, 'external-dir');
    fs.mkdirSync(destParentEscape, { recursive: true });
    fs.mkdirSync(externalDir, { recursive: true });
    fs.symlinkSync(externalDir, path.join(destParentEscape, 'escaped-parent'));

    const tgzParentEscape = buildTestTarGz([
      { name: 'package/escaped-parent/link.js', type: '2', linkName: '../ok.js' },
    ]);
    await assert.rejects(
      () => extractTarGzSafe(tgzParentEscape, destParentEscape, { filterUnused: false }),
      /拒绝通过符号链接写入目标路径/,
    );
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('hardening-5: BFS dependency resolution enforces maxPackages and maxDependencyDepth caps and cleans stageDir', async () => {
  assert.equal(DEFAULT_MAX_PACKAGES, 1500);
  assert.equal(DEFAULT_MAX_DEPENDENCY_DEPTH, 16);

  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-h5-'));
  try {
    // 1. Package count cap (wide fan-out)
    const stageCountCap = path.join(tmp, 'stage-count-cap');
    const wideDeps = {};
    for (let i = 0; i < 12; i += 1) {
      wideDeps[`pkg-${i}`] = '1.0.0';
    }
    const wideFetcher = async (url) => {
      const u = new URL(url);
      const name = decodeURIComponent(u.pathname.slice(1));
      if (name === '@deepseek-ai/dsh') {
        return makeFakeResponse(200, {
          versions: {
            '0.4.3': {
              name: '@deepseek-ai/dsh',
              version: '0.4.3',
              dependencies: wideDeps,
              dist: { tarball: 'https://reg.example.test/dsh.tgz', integrity: 'sha512-AAAA' },
            },
          },
        });
      }
      return makeFakeResponse(200, {
        versions: {
          '1.0.0': {
            name,
            version: '1.0.0',
            dist: { tarball: `https://reg.example.test/${name}.tgz`, integrity: 'sha512-AAAA' },
          },
        },
      });
    };

    await assert.rejects(
      () =>
        installDshIntoSlot({
          version: '0.4.3',
          stageDir: stageCountCap,
          registries: ['https://reg.example.test'],
          maxPackages: 8,
          fetcher: wideFetcher,
        }),
      /依赖包总数超出安全上限 \(8\)/,
    );
    assert.equal(fs.existsSync(stageCountCap), false, 'stageDir must be cleaned up on maxPackages exceeded');

    // 2. Nesting depth cap (malicious conflicting circular dependency: a@1 -> b@1 -> a@2 -> b@2 -> ...)
    const stageDepthCap = path.join(tmp, 'stage-depth-cap');
    const buildConflictVersions = (selfName, otherName) => {
      const versions = {};
      for (let v = 1; v <= 30; v += 1) {
        const nextVer = selfName === 'cycle-a' ? v : v + 1;
        versions[`${v}.0.0`] = {
          name: selfName,
          version: `${v}.0.0`,
          dependencies: { [otherName]: `${nextVer}.0.0` },
          dist: { tarball: `https://reg.example.test/${selfName}-${v}.tgz`, integrity: 'sha512-AAAA' },
        };
      }
      return { versions };
    };
    const cyclePackuments = {
      '@deepseek-ai/dsh': {
        versions: {
          '0.4.4': {
            name: '@deepseek-ai/dsh',
            version: '0.4.4',
            dependencies: { 'cycle-a': '1.0.0' },
            dist: { tarball: 'https://reg.example.test/dsh.tgz', integrity: 'sha512-AAAA' },
          },
        },
      },
      'cycle-a': buildConflictVersions('cycle-a', 'cycle-b'),
      'cycle-b': buildConflictVersions('cycle-b', 'cycle-a'),
    };
    const cycleFetcher = async (url) => {
      const name = decodeURIComponent(new URL(url).pathname.slice(1));
      if (cyclePackuments[name]) return makeFakeResponse(200, cyclePackuments[name]);
      return makeFakeResponse(404, { error: 'not found' });
    };

    await assert.rejects(
      () =>
        installDshIntoSlot({
          version: '0.4.4',
          stageDir: stageDepthCap,
          registries: ['https://reg.example.test'],
          fetcher: cycleFetcher,
        }),
      /依赖嵌套深度超出安全上限 \(16\)/,
    );
    assert.equal(fs.existsSync(stageDepthCap), false, 'stageDir must be cleaned up on maxDependencyDepth exceeded');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
