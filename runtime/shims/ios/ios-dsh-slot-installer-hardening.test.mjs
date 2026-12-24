import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { Readable } from 'node:stream';
import test from 'node:test';
import zlib from 'node:zlib';

import {
  cancelResponseBodyQuietly,
  DEFAULT_MAX_DEPENDENCY_DEPTH,
  DEFAULT_MAX_PACKAGES,
  DEFAULT_MAX_REDIRECTS,
  extractTarGzSafe,
  fetchWithTimeout,
  installDshIntoSlot,
  isAllowedTarballUrl,
  isPrivateOrLoopbackHostname,
  isValidNpmPackageName,
  normalizeRegistries,
  parseIpv6Hextets,
  parseNpmDependencySpec,
  parsePaxRecords,
  readResponseBufferBounded,
  readTarNumber,
  resolveAndValidateHost,
  verifyIntegrity,
  writeRegularFileNoFollow,
} from './ios-dsh-slot-installer.mjs';

function buildTarHeader({
  name,
  type = '0',
  size = 0,
  linkName = '',
  mode = type === '5' ? 0o755 : 0o644,
  corruptChecksum = false,
  rawChecksum = null,
  rawMode = null,
  rawSize = null,
}) {
  const header = Buffer.alloc(512, 0);
  header.write(name.slice(0, 100), 0, 'utf8');
  header.write(rawMode !== null ? rawMode : `${mode.toString(8).padStart(7, '0')}\0`, 100, 8, 'ascii');
  header.write('0000000\0', 108, 'ascii');
  header.write('0000000\0', 116, 'ascii');
  header.write(rawSize !== null ? rawSize : `${size.toString(8).padStart(11, '0')}\0`, 124, 12, 'ascii');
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
      size: entry.size !== undefined ? entry.size : data.length,
      linkName: entry.linkName || '',
      mode: entry.mode,
      corruptChecksum: entry.corruptChecksum,
      rawChecksum: entry.rawChecksum,
      rawMode: entry.rawMode ?? null,
      rawSize: entry.rawSize ?? null,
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

test('hardening-6: complete IPv4/IPv6 parser, reserved/transition ranges, internal suffixes, credential URLs, and normalizeRegistries', () => {
  // IPv6 full 8-group expansion & zone-id stripping
  assert.deepEqual(parseIpv6Hextets('[0000:0000:0000:0000:0000:0000:0000:0001]'), [0, 0, 0, 0, 0, 0, 0, 1]);
  assert.deepEqual(parseIpv6Hextets('fe80::1%en0'), [0xfe80, 0, 0, 0, 0, 0, 0, 1]);
  assert.deepEqual(parseIpv6Hextets('[fe80::1%25en0]'), [0xfe80, 0, 0, 0, 0, 0, 0, 1]);
  assert.deepEqual(parseIpv6Hextets('::ffff:127.0.0.1'), [0, 0, 0, 0, 0, 0xffff, 0x7f00, 0x0001]);
  assert.deepEqual(parseIpv6Hextets('::127.0.0.1'), [0, 0, 0, 0, 0, 0, 0x7f00, 0x0001]);
  assert.deepEqual(parseIpv6Hextets('64:ff9b::10.0.0.1'), [0x0064, 0xff9b, 0, 0, 0, 0, 0x0a00, 0x0001]);
  assert.deepEqual(parseIpv6Hextets('2606:4700:4700::1111'), [0x2606, 0x4700, 0x4700, 0, 0, 0, 0, 0x1111]);
  assert.equal(parseIpv6Hextets('1:2:3::4:5:6:7:8'), null);
  assert.equal(parseIpv6Hextets('not-an-ipv6'), null);

  // Private / reserved / transition hostnames that MUST be blocked
  const blockedHosts = [
    // Expanded IPv6 & IPv4-mapped / IPv4-compatible
    '0000:0000:0000:0000:0000:0000:0000:0001',
    '[0:0:0:0:0:0:0:0]',
    '[0:0:0:0:0:ffff:127.0.0.1]',
    '[0:0:0:0:0:ffff:7f00:1]',
    '[::127.0.0.1]',
    '[0:0:0:0:0:0:127.0.0.1]',
    '[::10.0.0.1]',
    '[::ffff:198.18.0.1]',
    // Zone-ID stripped link-local
    'fe80::1%en0',
    'fe80::1%25en0',
    '[fe80::1%en0]',
    // NAT64 well-known & local-use
    '[64:ff9b::127.0.0.1]',
    '[64:ff9b::169.254.169.254]',
    '[64:ff9b:0:0:0:0:7f00:1]',
    '[64:ff9b:1::1]',
    '[64:ff9b:1:abcd::1]',
    // 6to4 & Teredo & IPv6 doc/benchmark
    '[2002:7f00:0001::1]',
    '[2002:a9fe:a9fe::1]',
    '[2001:0::1]',
    '[2001:0000:4136:e378:8000:63bf:3fff:fdd2]',
    '[2001:db8::1]',
    '[2001:2::1]',
    // IPv4 benchmark / documentation / IETF reserved ranges
    '192.0.0.1',
    '192.0.2.1',
    '198.18.0.1',
    '198.19.255.254',
    '198.51.100.42',
    '203.0.113.9',
    '192.88.99.1',
    // Internal domain suffixes
    'printer.local',
    'my-device.local.',
    'service.internal',
    'metadata.google.internal',
    'router.home.arpa',
    'sub.localhost',
  ];
  for (const h of blockedHosts) {
    assert.equal(isPrivateOrLoopbackHostname(h), true, `must classify as private/reserved: ${h}`);
  }

  // Public hosts & IPs MUST remain allowed
  const publicHosts = [
    'registry.npmjs.org',
    'registry.npmmirror.com',
    '1.1.1.1',
    '8.8.8.8',
    '198.51.101.1',
    '203.0.114.1',
    '[2606:4700:4700::1111]',
    '2606:4700:4700::1111',
    '[::ffff:1.1.1.1]',
  ];
  for (const h of publicHosts) {
    assert.equal(isPrivateOrLoopbackHostname(h), false, `must allow public host: ${h}`);
  }

  // isAllowedTarballUrl blocks credentials & reserved/transition/internal URLs
  const blockedUrls = [
    'https://user:pass@registry.npmjs.org/pkg.tgz',
    'https://token@registry.npmjs.org/pkg.tgz',
    'https://:secret@registry.npmjs.org/pkg.tgz',
    'https://[0000:0000:0000:0000:0000:0000:0000:0001]/a.tgz',
    'https://[0:0:0:0:0:ffff:127.0.0.1]/a.tgz',
    'https://[::127.0.0.1]/a.tgz',
    'https://[64:ff9b::127.0.0.1]/a.tgz',
    'https://[64:ff9b:1::1]/a.tgz',
    'https://[2002:7f00:1::1]/a.tgz',
    'https://[2001:0::1]/a.tgz',
    'https://192.0.0.1/a.tgz',
    'https://192.0.2.10/a.tgz',
    'https://198.18.0.1/a.tgz',
    'https://198.51.100.1/a.tgz',
    'https://203.0.113.1/a.tgz',
    'https://nas.local/a.tgz',
    'https://api.internal/a.tgz',
    'https://metadata.google.internal/computeMetadata/v1/',
    'https://box.home.arpa/a.tgz',
  ];
  for (const u of blockedUrls) {
    assert.equal(isAllowedTarballUrl(u, new Set()), null, `isAllowedTarballUrl must reject: ${u}`);
  }

  // normalizeRegistries rejects credential URLs and private/reserved HTTPS mirrors
  const filtered = normalizeRegistries([
    'https://user:pass@registry.npmjs.org',
    'https://169.254.169.254',
    'https://10.0.0.1',
    'https://198.18.0.1',
    'https://[fc00::1]',
    'https://[64:ff9b::127.0.0.1]',
    'https://[2002:7f00:1::1]',
    'https://[2001:0::1]',
    'https://[::127.0.0.1]',
    'https://metadata.google.internal',
    'https://mirror.local',
    'https://mirror.home.arpa',
    'http://user:pass@127.0.0.1:18080',
    'https://registry.npmjs.org/',
    'http://127.0.0.1:18080/',
  ]);
  assert.deepEqual(filtered, ['https://registry.npmjs.org', 'http://127.0.0.1:18080']);

  assert.throws(
    () =>
      normalizeRegistries([
        'https://user:pass@registry.npmjs.org',
        'https://169.254.169.254',
        'https://metadata.google.internal',
      ]),
    /未配置有效的 HTTPS npm 镜像源/,
  );
});

test('hardening-7: default transport enforces DNS validation, pins IP + TLS SNI against DNS rebinding, and guards redirects', async () => {
  const makeMockNodeRequest = (handler) => {
    const calls = [];
    const reqFn = (options, cb) => {
      calls.push(options);
      const req = new EventEmitter();
      req.destroyed = false;
      req.destroy = (err) => {
        req.destroyed = true;
        if (err) queueMicrotask(() => req.emit('error', err));
      };
      req.end = () => {
        queueMicrotask(() => {
          if (req.destroyed) return;
          const reply = handler(options);
          const stream = Readable.from(reply.body ? [Buffer.from(reply.body)] : []);
          stream.statusCode = reply.status;
          stream.headers = reply.headers || {};
          cb(stream);
        });
      };
      return req;
    };
    return { reqFn, calls };
  };

  // 1. Reject DNS resolving to private / metadata / IPv6 reserved / zone-id / NAT64 / mixed public+private
  const badDnsCases = [
    { host: 'rebind-meta.example', records: [{ address: '169.254.169.254', family: 4 }] },
    { host: 'rebind-rfc1918.example', records: [{ address: '10.0.0.5', family: 4 }] },
    { host: 'rebind-bench.example', records: [{ address: '198.18.0.1', family: 4 }] },
    { host: 'rebind-v6-linklocal.example', records: [{ address: 'fe80::1%en0', family: 6 }] },
    { host: 'rebind-nat64.example', records: [{ address: '64:ff9b::127.0.0.1', family: 6 }] },
    { host: 'rebind-teredo.example', records: [{ address: '2001:0::1', family: 6 }] },
    { host: 'rebind-6to4.example', records: [{ address: '2002:7f00:1::1', family: 6 }] },
    {
      host: 'mixed-public-and-private.example',
      records: [
        { address: '1.1.1.1', family: 4 },
        { address: '127.0.0.1', family: 4 },
      ],
    },
  ];
  for (const sc of badDnsCases) {
    let connectAttempted = false;
    await assert.rejects(
      () =>
        fetchWithTimeout(null, `https://${sc.host}/pkg.tgz`, {
          timeoutMs: 5_000,
          dnsLookup: async () => sc.records,
          httpsRequest: () => {
            connectAttempted = true;
            throw new Error('must never open socket to private IP');
          },
        }),
      /拒绝 DNS 解析到内网或保留地址/,
      `must reject DNS SSRF for ${sc.host}`,
    );
    assert.equal(connectAttempted, false, `must never call https.request for ${sc.host}`);
  }

  // 2. Pin validated IP + TLS SNI servername + Host header + pinned custom lookup (prevents DNS rebinding)
  let lookupCallCount = 0;
  const rebindingDns = async (host) => {
    lookupCallCount += 1;
    // First lookup returns public IP; a second lookup (if Node re-resolved!) would return 127.0.0.1
    if (lookupCallCount === 1) {
      return [{ address: '104.16.18.35', family: 4 }];
    }
    return [{ address: '127.0.0.1', family: 4 }];
  };
  const { reqFn: okHttpsReq, calls: okCalls } = makeMockNodeRequest(() => ({
    status: 200,
    headers: { 'content-type': 'application/json' },
    body: '{"ok":true}',
  }));
  const pinnedRes = await fetchWithTimeout(null, 'https://registry.example.test/pkg.tgz', {
    headers: { 'User-Agent': 'GrassBag-Test/1.0' },
    timeoutMs: 5_000,
    dnsLookup: rebindingDns,
    httpsRequest: okHttpsReq,
  });
  assert.equal(pinnedRes.status, 200);
  assert.equal(lookupCallCount, 1, 'DNS lookup must run once per hop');
  assert.equal(okCalls.length, 1);
  assert.equal(okCalls[0].hostname, '104.16.18.35', 'socket must connect to pinned IP');
  assert.equal(okCalls[0].host, '104.16.18.35');
  assert.equal(okCalls[0].servername, 'registry.example.test', 'TLS SNI servername must match original host');
  assert.equal(okCalls[0].headers.Host, 'registry.example.test', 'Host header must match original host');
  // Verify custom lookup passed to https.request always returns the pinned IP without re-resolving
  await new Promise((resolve, reject) => {
    okCalls[0].lookup('registry.example.test', {}, (err, addr, fam) => {
      if (err) return reject(err);
      assert.equal(addr, '104.16.18.35');
      assert.equal(fam, 4);
      resolve();
    });
  });
  assert.equal(lookupCallCount, 1, 'custom socket lookup must never invoke DNS again');

  // 3. 3xx redirect to a domain resolving to private IP must be blocked before connecting
  const { reqFn: redirectHttpsReq, calls: redirectCalls } = makeMockNodeRequest((opts) => {
    if (opts.servername === 'start.example.test') {
      return {
        status: 302,
        headers: { location: 'https://evil-internal-alias.example.test/secret.tgz' },
        body: '',
      };
    }
    throw new Error('must never connect to redirected private-IP host');
  });
  await assert.rejects(
    () =>
      fetchWithTimeout(null, 'https://start.example.test/pkg.tgz', {
        timeoutMs: 5_000,
        dnsLookup: async (host) => {
          if (host === 'start.example.test') return [{ address: '1.1.1.1', family: 4 }];
          if (host === 'evil-internal-alias.example.test') return [{ address: '169.254.169.254', family: 4 }];
          throw new Error(`unexpected host: ${host}`);
        },
        httpsRequest: redirectHttpsReq,
      }),
    /拒绝 DNS 解析到内网或保留地址/,
  );
  assert.equal(redirectCalls.length, 1, 'must stop before connecting to redirected private-IP host');

  // 4. End-to-end installDshIntoSlot using real local HTTP server (no custom fetcher!)
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-h7-'));
  const validTgz = buildTestTarGz([
    { name: 'package/package.json', data: JSON.stringify({ name: '@deepseek-ai/dsh', version: '0.4.5' }) },
    { name: 'package/lib/bin.js', data: 'export {};\n' },
  ]);
  const integrity = sriSha512(validTgz);

  let server;
  try {
    server = http.createServer((req, res) => {
      if (req.url === '/dsh-0.4.5.tgz') {
        res.writeHead(200, { 'content-type': 'application/octet-stream', 'content-length': String(validTgz.length) });
        res.end(validTgz);
        return;
      }
      if (req.url === '/redirect-ssrf.tgz') {
        res.writeHead(302, { location: 'https://rebind-target.example.test/dsh.tgz' });
        res.end();
        return;
      }
      const origin = `http://127.0.0.1:${server.address().port}`;
      const tarballPath = req.url?.includes('0.4.6') ? '/redirect-ssrf.tgz' : '/dsh-0.4.5.tgz';
      const body = JSON.stringify({
        versions: {
          '0.4.5': {
            name: '@deepseek-ai/dsh',
            version: '0.4.5',
            dist: { tarball: `${origin}${tarballPath}`, integrity },
          },
          '0.4.6': {
            name: '@deepseek-ai/dsh',
            version: '0.4.6',
            dist: { tarball: `${origin}/redirect-ssrf.tgz`, integrity },
          },
        },
      });
      res.writeHead(200, { 'content-type': 'application/json', 'content-length': String(Buffer.byteLength(body)) });
      res.end(body);
    });
    await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
    const origin = `http://127.0.0.1:${server.address().port}`;

    // 4a. Succeeds end-to-end with default http.request transport on allowlisted loopback
    const stageOk = path.join(tmp, 'stage-loopback-ok');
    const result = await installDshIntoSlot({
      version: '0.4.5',
      stageDir: stageOk,
      registries: [origin],
    });
    assert.equal(result.ok, true);
    assert.equal(fs.existsSync(path.join(stageOk, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'bin.js')), true);

    // 4b. Rejects redirect to DNS-poisoned HTTPS host and cleans up stageDir
    const stageSsrf = path.join(tmp, 'stage-redirect-ssrf');
    await assert.rejects(
      () =>
        installDshIntoSlot({
          version: '0.4.6',
          stageDir: stageSsrf,
          registries: [origin],
          dnsLookup: async (host) => {
            if (host === 'rebind-target.example.test') return [{ address: '10.0.0.1', family: 4 }];
            throw new Error(`unexpected lookup: ${host}`);
          },
        }),
      /拒绝 DNS 解析到内网或保留地址/,
    );
    assert.equal(fs.existsSync(stageSsrf), false, 'stageDir must be cleaned up on DNS SSRF redirect failure');

    // 4c. resolveAndValidateHost blocks non-loopback resolution for allowlisted localhost
    await assert.rejects(
      () =>
        resolveAndValidateHost(new URL('http://localhost:18080/pkg.tgz'), {
          allowedLoopbackOrigins: new Set(['http://localhost:18080']),
          dnsLookup: async () => [{ address: '169.254.169.254', family: 4 }],
        }),
      /拒绝回环白名单主机解析到非回环地址/,
    );
  } finally {
    if (server) {
      await new Promise((resolve) => server.close(resolve));
    }
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('hardening-8: verifyIntegrity enforces W3C SRI strongest-algorithm-group without downgrading to weaker hashes', async () => {
  const payload = Buffer.from('grassbag-ios-dsh-tarball-payload', 'utf8');
  const goodSha512 = `sha512-${crypto.createHash('sha512').update(payload).digest('base64')}`;
  const goodSha384 = `sha384-${crypto.createHash('sha384').update(payload).digest('base64')}`;
  const goodSha256 = `sha256-${crypto.createHash('sha256').update(payload).digest('base64')}`;
  const goodSha1 = `sha1-${crypto.createHash('sha1').update(payload).digest('base64')}`;
  const goodShasum = crypto.createHash('sha1').update(payload).digest('hex');

  const badSha512 = `sha512-${Buffer.alloc(64, 0xaa).toString('base64')}`;
  const badSha384 = `sha384-${Buffer.alloc(48, 0xbb).toString('base64')}`;
  const badSha256 = `sha256-${Buffer.alloc(32, 0xcc).toString('base64')}`;

  // Downgrade attacks MUST fail immediately
  assert.throws(
    () => verifyIntegrity(payload, { integrity: `${badSha512} ${goodSha256}` }, 'downgrade-512-256'),
    /完整性校验失败（dist\.integrity 最强算法 sha512 不匹配）/,
  );
  assert.throws(
    () => verifyIntegrity(payload, { integrity: `${goodSha256} ${badSha512}` }, 'downgrade-256-512-order'),
    /完整性校验失败（dist\.integrity 最强算法 sha512 不匹配）/,
  );
  assert.throws(
    () => verifyIntegrity(payload, { integrity: `${badSha512} ${goodSha1}`, shasum: goodShasum }, 'downgrade-512-1'),
    /完整性校验失败（dist\.integrity 最强算法 sha512 不匹配）/,
  );
  assert.throws(
    () => verifyIntegrity(payload, { integrity: `${badSha384} ${goodSha256}` }, 'downgrade-384-256'),
    /完整性校验失败（dist\.integrity 最强算法 sha384 不匹配）/,
  );
  assert.throws(
    () => verifyIntegrity(payload, { integrity: `${badSha256} ${goodSha1}` }, 'downgrade-256-1'),
    /完整性校验失败（dist\.integrity 最强算法 sha256 不匹配）/,
  );

  // Valid strongest-group cases MUST succeed
  assert.deepEqual(
    verifyIntegrity(payload, { integrity: `${badSha512} ${goodSha512}` }, 'multi-same-strongest'),
    { algorithm: 'sha512', verified: true },
  );
  assert.deepEqual(
    verifyIntegrity(payload, { integrity: `${badSha256} ${goodSha512}` }, 'strongest-wins-over-bad-weak'),
    { algorithm: 'sha512', verified: true },
  );
  assert.deepEqual(
    verifyIntegrity(payload, { integrity: `${goodSha384}?ct=application/gzip ${badSha256}` }, 'sri-options'),
    { algorithm: 'sha384', verified: true },
  );

  // End-to-end installDshIntoSlot rejects SRI downgrade and cleans up stageDir
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-h8-'));
  try {
    const stageDir = path.join(tmp, 'stage-sri-downgrade');
    const tgz = buildTestTarGz([
      { name: 'package/package.json', data: JSON.stringify({ name: '@deepseek-ai/dsh', version: '0.4.7' }) },
      { name: 'package/lib/bin.js', data: 'export {};\n' },
    ]);
    const tgzSha256 = `sha256-${crypto.createHash('sha256').update(tgz).digest('base64')}`;
    await assert.rejects(
      () =>
        installDshIntoSlot({
          version: '0.4.7',
          stageDir,
          registries: ['https://reg.example.test'],
          fetcher: async (url) => {
            if (url.endsWith('.tgz')) return makeFakeResponse(200, tgz);
            return makeFakeResponse(200, {
              versions: {
                '0.4.7': {
                  name: '@deepseek-ai/dsh',
                  version: '0.4.7',
                  dist: {
                    tarball: 'https://reg.example.test/dsh-0.4.7.tgz',
                    integrity: `${badSha512} ${tgzSha256}`,
                  },
                },
              },
            });
          },
        }),
      /完整性校验失败（dist\.integrity 最强算法 sha512 不匹配）/,
    );
    assert.equal(fs.existsSync(stageDir), false, 'stageDir must be cleaned up on SRI downgrade rejection');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

function buildPaxRecord(key, value) {
  const body = ` ${key}=${value}\n`;
  const bodyBytes = Buffer.byteLength(body, 'utf8');
  let len = bodyBytes + 1;
  while (String(len).length + bodyBytes !== len) {
    len = String(len).length + bodyBytes;
  }
  return Buffer.from(`${len}${body}`, 'utf8');
}

test('hardening-9: readTarNumber and extractTarGzSafe strictly validate ASCII octal fields and reject invalid or overflowing values', async () => {
  // Valid empty and octal values
  assert.equal(readTarNumber(Buffer.alloc(12, 0), 0, 12), 0);
  assert.equal(readTarNumber(Buffer.from('            ', 'ascii'), 0, 12), 0);
  assert.equal(readTarNumber(Buffer.from('0000644\0', 'ascii'), 0, 8), 0o644);
  assert.equal(readTarNumber(Buffer.from('  0000755 \0 ', 'ascii'), 0, 12), 0o755);

  const maxSafeOctal = Number.MAX_SAFE_INTEGER.toString(8); // '377777777777777777'
  assert.equal(readTarNumber(Buffer.from(maxSafeOctal, 'ascii'), 0, maxSafeOctal.length), Number.MAX_SAFE_INTEGER);
  const maxSafePadded = `0000${maxSafeOctal}`;
  assert.equal(readTarNumber(Buffer.from(maxSafePadded, 'ascii'), 0, maxSafePadded.length), Number.MAX_SAFE_INTEGER);

  // Invalid non-octal / trailing / negative / sign / control characters MUST throw
  const invalidOctals = ['128', '999', '007abc', '-5', '+7', '007 12', '007\n', '0x10', 'abc'];
  for (const raw of invalidOctals) {
    const b = Buffer.alloc(12, 0);
    b.write(raw, 0, 'ascii');
    assert.throws(
      () => readTarNumber(b, 0, 12),
      /拒绝非法 TAR 八进制数值字段/,
      `must reject malformed octal field: ${JSON.stringify(raw)}`,
    );
  }

  // Overflow beyond Number.MAX_SAFE_INTEGER MUST throw
  const overflowOctals = ['400000000000000000', '777777777777777777', '7'.repeat(24)];
  for (const raw of overflowOctals) {
    const b = Buffer.from(raw, 'ascii');
    assert.throws(
      () => readTarNumber(b, 0, b.length),
      /拒绝 TAR 溢出八进制数值字段/,
      `must reject overflowing octal field: ${raw}`,
    );
  }

  // End-to-end extractTarGzSafe rejects malformed octal in TAR header size/mode
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-h9-'));
  try {
    const malformedTarCases = [
      { label: 'bad-size-128', entry: { name: 'package/index.js', rawSize: '00000000128\0' } },
      { label: 'bad-size-trailing', entry: { name: 'package/index.js', rawSize: '00000007abc\0' } },
      { label: 'bad-size-negative', entry: { name: 'package/index.js', rawSize: '-5\0' } },
      { label: 'bad-mode-trailing', entry: { name: 'package/index.js', rawMode: '007abc\0' } },
    ];
    for (const sc of malformedTarCases) {
      const tgz = buildTestTarGz([sc.entry]);
      await assert.rejects(
        () => extractTarGzSafe(tgz, path.join(tmp, sc.label)),
        /拒绝非法 TAR 八进制数值字段/,
        `extractTarGzSafe must reject ${sc.label}`,
      );
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('hardening-10: parsePaxRecords and extractTarGzSafe strictly validate PAX framing and pax.size', async () => {
  // Valid PAX records (including multi-byte UTF-8)
  assert.deepEqual(parsePaxRecords(Buffer.alloc(0)), {});
  const validPaxBuf = Buffer.concat([
    buildPaxRecord('path', 'package/中文文件.txt'),
    buildPaxRecord('size', '42'),
  ]);
  assert.deepEqual(parsePaxRecords(validPaxBuf), {
    path: 'package/中文文件.txt',
    size: '42',
  });

  // Malformed PAX records MUST throw instead of silently breaking
  const malformedPaxBuffers = [
    { label: 'missing-space', buf: Buffer.from('10size=5\n', 'utf8'), pattern: /缺少长度分隔空格/ },
    { label: 'leading-space', buf: Buffer.from(' 10 size=5\n', 'utf8'), pattern: /缺少长度分隔空格/ },
    { label: 'non-decimal-len', buf: Buffer.from('12abc size=5\n', 'utf8'), pattern: /长度非法/ },
    { label: 'negative-len', buf: Buffer.from('-9 size=5\n', 'utf8'), pattern: /长度非法/ },
    { label: 'plus-len', buf: Buffer.from('+9 size=5\n', 'utf8'), pattern: /长度非法/ },
    { label: 'zero-len', buf: Buffer.from('0 a=1\n', 'utf8'), pattern: /长度越界/ },
    { label: 'too-short-len', buf: Buffer.from('4 a=1\n', 'utf8'), pattern: /长度越界/ },
    { label: 'exceed-buffer-len', buf: Buffer.from('99 size=5\n', 'utf8'), pattern: /长度越界/ },
    { label: 'missing-trailing-lf', buf: Buffer.from('10 size=12', 'utf8'), pattern: /缺少尾部换行符/ },
    { label: 'missing-equals', buf: Buffer.from('8 foo12\n', 'utf8'), pattern: /缺少有效键值分隔符/ },
    { label: 'empty-key', buf: Buffer.from('7 =bar\n', 'utf8'), pattern: /缺少有效键值分隔符/ },
  ];
  for (const sc of malformedPaxBuffers) {
    assert.throws(
      () => parsePaxRecords(sc.buf),
      sc.pattern,
      `parsePaxRecords must reject ${sc.label}`,
    );
  }

  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-h10-'));
  try {
    // 1. Malformed PAX record inside TAR archive MUST reject
    const tgzBadPax = buildTestTarGz([
      { name: 'package/PaxHeader', type: 'x', data: Buffer.from('10 size=12', 'utf8') },
      { name: 'package/index.js', data: 'ok\n' },
    ]);
    await assert.rejects(
      () => extractTarGzSafe(tgzBadPax, path.join(tmp, 'bad-pax-lf')),
      /缺少尾部换行符/,
    );

    // 2. Invalid pax.size values (empty string, negative, float, non-numeric, overflow) MUST reject
    const badPaxSizes = [
      { label: 'empty', val: '', pattern: /拒绝非法 PAX size 字段/ },
      { label: 'negative', val: '-1', pattern: /拒绝非法 PAX size 字段/ },
      { label: 'float', val: '12.5', pattern: /拒绝非法 PAX size 字段/ },
      { label: 'scientific', val: '1e2', pattern: /拒绝非法 PAX size 字段/ },
      { label: 'trailing-junk', val: '12abc', pattern: /拒绝非法 PAX size 字段/ },
      { label: 'whitespace', val: ' 12 ', pattern: /拒绝非法 PAX size 字段/ },
      { label: 'overflow', val: '9007199254740992', pattern: /拒绝溢出或非法的 PAX size 字段/ },
    ];
    for (const sc of badPaxSizes) {
      const tgzPerFile = buildTestTarGz([
        { name: 'package/PaxHeader', type: 'x', data: buildPaxRecord('size', sc.val) },
        { name: 'package/index.js', data: 'console.log(1);\n' },
      ]);
      await assert.rejects(
        () => extractTarGzSafe(tgzPerFile, path.join(tmp, `bad-x-${sc.label}`)),
        sc.pattern,
        `extractTarGzSafe must reject per-file pax.size=${JSON.stringify(sc.val)}`,
      );

      const tgzGlobal = buildTestTarGz([
        { name: 'package/GlobalPax', type: 'g', data: buildPaxRecord('size', sc.val) },
        { name: 'package/index.js', data: 'console.log(1);\n' },
      ]);
      await assert.rejects(
        () => extractTarGzSafe(tgzGlobal, path.join(tmp, `bad-g-${sc.label}`)),
        sc.pattern,
        `extractTarGzSafe must reject global pax.size=${JSON.stringify(sc.val)}`,
      );
    }

    // 3. Valid PAX size overrides zero header size and extracts exact bytes
    const payload = Buffer.from('hello-from-pax-ok', 'utf8');
    const paxData = Buffer.concat([
      buildPaxRecord('path', 'package/pax-ok.txt'),
      buildPaxRecord('size', String(payload.length)),
    ]);
    const tgzValidPax = buildTestTarGz([
      { name: 'package/PaxHeader', type: 'x', data: paxData },
      { name: 'package/placeholder', size: 0, data: payload },
    ]);
    const destValid = path.join(tmp, 'valid-pax');
    const res = await extractTarGzSafe(tgzValidPax, destValid, { filterUnused: false });
    assert.equal(res.bytesWritten, payload.length);
    assert.equal(fs.readFileSync(path.join(destValid, 'pax-ok.txt'), 'utf8'), 'hello-from-pax-ok');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('hardening-11: response body cancel() is always invoked on overflow, abort, stream error, and non-2xx packument/tarball responses', async () => {
  // 1. cancelResponseBodyQuietly swallows cancel errors and supports Node IncomingMessage destroy()
  let throwingCancelCalls = 0;
  await cancelResponseBodyQuietly({
    body: {
      async cancel() {
        throwingCancelCalls += 1;
        throw new Error('already closed');
      },
    },
  });
  assert.equal(throwingCancelCalls, 1);

  let destroyCalls = 0;
  const fakeIncoming = {
    destroyed: false,
    destroy() {
      destroyCalls += 1;
      this.destroyed = true;
    },
  };
  await cancelResponseBodyQuietly({ body: fakeIncoming });
  await cancelResponseBodyQuietly({ body: fakeIncoming });
  assert.equal(destroyCalls, 1, 'destroy() must be idempotent once destroyed');

  // 2. readResponseBufferBounded: pre-aborted AbortSignal cancels body
  {
    const ac = new AbortController();
    ac.abort('pre-cancelled');
    let cancelled = 0;
    const res = {
      headers: new Map(),
      body: {
        async cancel() {
          cancelled += 1;
        },
        async *[Symbol.asyncIterator]() {
          yield Buffer.from('should-not-read');
        },
      },
    };
    await assert.rejects(() => readResponseBufferBounded(res, 1024, ac.signal), (err) => err?.name === 'AbortError');
    assert.equal(cancelled, 1, 'pre-aborted signal must cancel response body');
  }

  // 3. readResponseBufferBounded: Content-Length > maxBytes cancels body before reading
  {
    let cancelled = 0;
    let iterated = false;
    const res = {
      headers: new Map([['content-length', '4096']]),
      body: {
        async cancel() {
          cancelled += 1;
        },
        async *[Symbol.asyncIterator]() {
          iterated = true;
          yield Buffer.alloc(16);
        },
      },
    };
    await assert.rejects(() => readResponseBufferBounded(res, 1024), /响应体积 \(4096 字节\) 超出安全上限/);
    assert.equal(iterated, false);
    assert.equal(cancelled, 1, 'Content-Length overflow must cancel response body');
  }

  // 4. readResponseBufferBounded: streaming chunk overflow cancels body
  {
    let cancelled = 0;
    const res = {
      headers: new Map(),
      body: {
        async cancel() {
          cancelled += 1;
        },
        async *[Symbol.asyncIterator]() {
          yield Buffer.alloc(600, 0x61);
          yield Buffer.alloc(600, 0x62);
          yield Buffer.alloc(600, 0x63);
        },
      },
    };
    await assert.rejects(() => readResponseBufferBounded(res, 1024), /下载体积超出安全上限 \(1024 字节\)/);
    assert.equal(cancelled, 1, 'mid-stream overflow must cancel response body');
  }

  // 5. readResponseBufferBounded: mid-stream AbortSignal cancels body (between chunks and while waiting)
  {
    const ac = new AbortController();
    let cancelled = 0;
    const res = {
      headers: new Map(),
      body: {
        async cancel() {
          cancelled += 1;
        },
        async *[Symbol.asyncIterator]() {
          yield Buffer.from('chunk-1');
          ac.abort('mid-stream-cancel');
          yield Buffer.from('chunk-2');
        },
      },
    };
    await assert.rejects(() => readResponseBufferBounded(res, 1024, ac.signal), (err) => err?.name === 'AbortError');
    assert.equal(cancelled, 1, 'mid-stream abort must cancel response body');
  }
  {
    const ac = new AbortController();
    let cancelled = 0;
    let unblock;
    const res = {
      headers: new Map(),
      body: {
        async cancel() {
          cancelled += 1;
          if (unblock) unblock();
        },
        async *[Symbol.asyncIterator]() {
          yield Buffer.from('chunk-1');
          await new Promise((resolve) => {
            unblock = resolve;
            queueMicrotask(() => ac.abort('blocked-stream-cancel'));
          });
          yield Buffer.from('chunk-2');
        },
      },
    };
    await assert.rejects(() => readResponseBufferBounded(res, 1024, ac.signal), (err) => err?.name === 'AbortError');
    assert.equal(cancelled, 1, 'async mid-stream abort while waiting must cancel response body');
  }

  // 6. readResponseBufferBounded: stream error and arrayBuffer() failure both cancel body
  {
    let cancelled = 0;
    const res = {
      headers: new Map(),
      body: {
        async cancel() {
          cancelled += 1;
        },
        async *[Symbol.asyncIterator]() {
          yield Buffer.from('partial');
          throw new Error('socket reset');
        },
      },
    };
    await assert.rejects(() => readResponseBufferBounded(res, 1024), /socket reset/);
    assert.equal(cancelled, 1, 'stream error must cancel response body');
  }
  {
    let cancelled = 0;
    const res = {
      headers: new Map(),
      body: {
        async cancel() {
          cancelled += 1;
        },
      },
      async arrayBuffer() {
        throw new Error('arrayBuffer decode failure');
      },
    };
    await assert.rejects(() => readResponseBufferBounded(res, 1024), /arrayBuffer decode failure/);
    assert.equal(cancelled, 1, 'arrayBuffer() failure must cancel response body');
  }

  // 7. End-to-end fetchPackument and downloadTarballWithFallback cancel non-2xx responses
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-h11-'));
  try {
    const validTgz = buildTestTarGz([
      { name: 'package/package.json', data: JSON.stringify({ name: '@deepseek-ai/dsh', version: '0.4.8' }) },
      { name: 'package/lib/bin.js', data: 'export {};\n' },
    ]);
    const integrity = sriSha512(validTgz);

    const makeTrackedResponse = (status, body) => {
      const base = makeFakeResponse(status, body);
      const tracker = { status, cancelCalls: 0 };
      const origCancel = base.body.cancel.bind(base.body);
      base.body.cancel = async () => {
        tracker.cancelCalls += 1;
        return origCancel();
      };
      return { res: base, tracker };
    };

    const packument503Trackers = [];
    const tarball502Trackers = [];
    const stageOk = path.join(tmp, 'stage-non2xx-fallback');

    const result = await installDshIntoSlot({
      version: '0.4.8',
      stageDir: stageOk,
      registries: ['https://reg-primary.example.test', 'https://reg-backup.example.test'],
      fetcher: async (url) => {
        if (url === 'https://reg-primary.example.test/@deepseek-ai%2Fdsh') {
          const { res, tracker } = makeTrackedResponse(503, 'upstream unavailable');
          packument503Trackers.push(tracker);
          return res;
        }
        if (url === 'https://reg-backup.example.test/@deepseek-ai%2Fdsh') {
          return makeFakeResponse(200, {
            versions: {
              '0.4.8': {
                name: '@deepseek-ai/dsh',
                version: '0.4.8',
                dist: {
                  tarball: 'https://reg-primary.example.test/dsh-0.4.8.tgz',
                  integrity,
                },
              },
            },
          });
        }
        if (url === 'https://reg-primary.example.test/dsh-0.4.8.tgz') {
          const { res, tracker } = makeTrackedResponse(502, 'bad gateway');
          tarball502Trackers.push(tracker);
          return res;
        }
        if (url === 'https://reg-backup.example.test/dsh-0.4.8.tgz') {
          return makeFakeResponse(200, validTgz);
        }
        return makeFakeResponse(404, 'not found');
      },
    });

    assert.equal(result.ok, true);
    assert.equal(packument503Trackers.length, 1);
    assert.equal(packument503Trackers[0].cancelCalls, 1, 'fetchPackument must cancel non-2xx response body');
    assert.equal(tarball502Trackers.length, 1);
    assert.equal(tarball502Trackers[0].cancelCalls, 1, 'downloadTarballWithFallback must cancel non-2xx response body');

    // Also verify default performPinnedRequest Node IncomingMessage is destroyed on non-2xx response
    const destroyedStreams = [];
    const mockHttpsRequest = (options, cb) => {
      const req = new EventEmitter();
      req.destroyed = false;
      req.destroy = () => {
        req.destroyed = true;
      };
      req.end = () => {
        queueMicrotask(() => {
          const stream = Readable.from([Buffer.from('error body')]);
          stream.statusCode = 500;
          stream.headers = { 'content-type': 'text/plain' };
          destroyedStreams.push(stream);
          cb(stream);
        });
      };
      return req;
    };
    const stagePinnedFail = path.join(tmp, 'stage-pinned-500');
    await assert.rejects(
      () =>
        installDshIntoSlot({
          version: '0.4.8',
          stageDir: stagePinnedFail,
          registries: ['https://reg-pinned.example.test'],
          dnsLookup: async () => [{ address: '1.1.1.1', family: 4 }],
          httpsRequest: mockHttpsRequest,
        }),
      /HTTP 500/,
    );
    assert.equal(destroyedStreams.length, 1);
    assert.equal(destroyedStreams[0].destroyed, true, 'performPinnedRequest IncomingMessage must be destroyed on HTTP 500');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('hardening-12: writeRegularFileNoFollow and extractTarGzSafe enforce O_NOFOLLOW against symlink replacement and TOCTOU', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-h12-'));
  try {
    const outsideSecret = path.join(tmp, 'outside-secret.txt');
    const outsideNew = path.join(tmp, 'outside-new.txt');
    fs.writeFileSync(outsideSecret, 'ORIGINAL_SECRET', 'utf8');

    // 1. Regular writes (including empty & overwrite) work with expected mode
    const regularPath = path.join(tmp, 'regular.bin');
    writeRegularFileNoFollow(regularPath, Buffer.from('first-payload', 'utf8'), 0o755);
    assert.equal(fs.readFileSync(regularPath, 'utf8'), 'first-payload');
    writeRegularFileNoFollow(regularPath, Buffer.alloc(0), 0o644);
    assert.equal(fs.readFileSync(regularPath).length, 0);

    // 2. Direct writeRegularFileNoFollow refuses existing and dangling symlinks with O_NOFOLLOW
    if (fs.constants.O_NOFOLLOW) {
      const symExisting = path.join(tmp, 'sym-existing.txt');
      const symDangling = path.join(tmp, 'sym-dangling.txt');
      fs.symlinkSync(outsideSecret, symExisting);
      fs.symlinkSync(outsideNew, symDangling);

      assert.throws(
        () => writeRegularFileNoFollow(symExisting, Buffer.from('OVERWRITTEN', 'utf8'), 0o644),
        (err) => err?.code === 'ELOOP' || err?.code === 'EMLINK',
        'O_NOFOLLOW must reject writing through existing symlink',
      );
      assert.equal(fs.readFileSync(outsideSecret, 'utf8'), 'ORIGINAL_SECRET', 'symlink target must remain untouched');

      assert.throws(
        () => writeRegularFileNoFollow(symDangling, Buffer.from('CREATED', 'utf8'), 0o644),
        (err) => err?.code === 'ELOOP' || err?.code === 'EMLINK',
        'O_NOFOLLOW must reject writing through dangling symlink',
      );
      assert.equal(fs.existsSync(outsideNew), false, 'dangling symlink target must not be created');
    }

    // 3. extractTarGzSafe rejects pre-existing symlink at targetPath without overwriting target
    const destPreExisting = path.join(tmp, 'extract-preexisting');
    fs.mkdirSync(destPreExisting, { recursive: true });
    fs.symlinkSync(outsideSecret, path.join(destPreExisting, 'target.txt'));
    const tgzTarget = buildTestTarGz([{ name: 'package/target.txt', data: 'ATTACK_PAYLOAD' }]);
    await assert.rejects(
      () => extractTarGzSafe(tgzTarget, destPreExisting, { filterUnused: false }),
      /拒绝通过符号链接写入目标路径|ELOOP/,
    );
    assert.equal(fs.readFileSync(outsideSecret, 'utf8'), 'ORIGINAL_SECRET');

    // 4. TOCTOU simulation: symlink is swapped in at targetPath right after assertNoSymlinkAncestor checks it
    if (fs.constants.O_NOFOLLOW) {
      const destToctou = path.join(tmp, 'extract-toctou');
      fs.mkdirSync(destToctou, { recursive: true });
      const raceTarget = path.resolve(destToctou, 'target.txt');
      let swapped = false;
      const origLstatSync = fs.lstatSync;
      fs.lstatSync = function patchedLstatSync(p, ...rest) {
        if (!swapped && path.resolve(String(p)) === raceTarget) {
          swapped = true;
          try {
            return origLstatSync.call(fs, p, ...rest);
          } catch (err) {
            if (err && err.code === 'ENOENT') {
              // Simulate attacker planting symlink immediately after lstatSync returns ENOENT
              fs.symlinkSync(outsideSecret, raceTarget);
            }
            throw err;
          }
        }
        return origLstatSync.call(fs, p, ...rest);
      };
      try {
        await assert.rejects(
          () => extractTarGzSafe(tgzTarget, destToctou, { filterUnused: false }),
          (err) => err?.code === 'ELOOP' || err?.code === 'EMLINK',
          'O_NOFOLLOW must reject TOCTOU symlink planted between lstatSync and openSync',
        );
      } finally {
        fs.lstatSync = origLstatSync;
      }
      assert.equal(swapped, true, 'TOCTOU race hook must have fired');
      assert.equal(
        fs.readFileSync(outsideSecret, 'utf8'),
        'ORIGINAL_SECRET',
        'O_NOFOLLOW must prevent TOCTOU overwrite of symlink target',
      );
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
