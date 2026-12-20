import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  truncateSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { PassThrough } from 'node:stream';

import {
  MODELS_DEV_CACHE_FILENAME,
  MODELS_DEV_MAX_RESPONSE_BYTES,
  createPinnedModelsDevFetcher,
  ensureModelsDevCatalog,
  isBlockedIpv4Octets,
  isBlockedModelsDevHost,
  lookupModelSpecFromCatalog,
  parseModelsDevCatalog,
  persistDiskCacheAsync,
  resetModelsDevCatalogForTest,
  resolveAndValidateModelsDevHost,
  tryLoadDiskCache,
  validateModelsDevRedirectUrl,
} from '../lib/models-dev.js';

const SAMPLE_CATALOG_JSON = {
  anthropic: {
    id: 'anthropic',
    name: 'Anthropic',
    models: {
      'r41-security-model': {
        id: 'r41-security-model',
        name: 'R41 Security Model',
        reasoning: true,
        modalities: { input: ['text', 'image'], output: ['text'] },
        limit: { context: 200000, output: 32000 },
      },
    },
  },
};

function makeMockHttpsRequest(handler) {
  return (reqOptions) => {
    const req = new EventEmitter();
    req.destroyed = false;
    req.destroy = (err) => {
      req.destroyed = true;
      if (err) {
        queueMicrotask(() => req.emit('error', err));
      }
    };
    req.end = () => {
      queueMicrotask(() => {
        try {
          const reply = handler(reqOptions, req);
          if (!reply) return;
          const res = new PassThrough();
          res.statusCode = reply.status ?? 200;
          res.headers = reply.headers ?? {};
          req.emit('response', res);
          if (reply.body !== undefined) {
            res.end(reply.body);
          } else {
            res.end();
          }
        } catch (err) {
          req.emit('error', err);
        }
      });
    };
    return req;
  };
}

test('isBlockedIpv4Octets and isBlockedModelsDevHost block RFC reserved IPv4/IPv6 ranges and internal suffixes', () => {
  // Newly added IPv4 reserved / documentation / benchmarking ranges
  const blockedIpv4 = [
    [192, 0, 0, 0],
    [192, 0, 0, 1],
    [192, 0, 0, 255],
    [192, 0, 2, 1],
    [192, 0, 2, 254],
    [198, 18, 0, 1],
    [198, 19, 255, 254],
    [198, 51, 100, 1],
    [198, 51, 100, 200],
    [203, 0, 113, 1],
    [203, 0, 113, 254],
  ];
  for (const [a, b, c, d] of blockedIpv4) {
    assert.equal(isBlockedIpv4Octets(a, b, c, d), true, `expected ${a}.${b}.${c}.${d} to be blocked`);
    assert.equal(isBlockedModelsDevHost(`${a}.${b}.${c}.${d}`), true);
    assert.equal(isBlockedModelsDevHost(`[::ffff:${a}.${b}.${c}.${d}]`), true);
    const check = validateModelsDevRedirectUrl(`https://${a}.${b}.${c}.${d}/api.json`);
    assert.equal(check.ok, false, `redirect to ${a}.${b}.${c}.${d} must be blocked`);
  }

  // Adjacent public IPv4 addresses must remain allowed
  const allowedIpv4 = [
    [1, 1, 1, 1],
    [8, 8, 8, 8],
    [192, 0, 1, 1],
    [192, 0, 3, 1],
    [198, 17, 255, 254],
    [198, 20, 0, 1],
    [198, 51, 99, 1],
    [203, 0, 112, 1],
    [203, 0, 114, 1],
  ];
  for (const [a, b, c, d] of allowedIpv4) {
    assert.equal(isBlockedIpv4Octets(a, b, c, d), false, `expected ${a}.${b}.${c}.${d} to be allowed`);
    assert.equal(isBlockedModelsDevHost(`${a}.${b}.${c}.${d}`), false);
  }

  // Newly added IPv6 special-purpose prefixes (NAT64, 6to4, Teredo, documentation, discard)
  const blockedIpv6 = [
    '[64:ff9b::1.2.3.4]',
    '[64:ff9b::7f00:1]',
    '[64:ff9b:1::1]',
    '[64:ff9b:1:abcd::42]',
    '[2002:c000:0201::1]',
    '[2002:7f00:0001::1]',
    '[2001:0::1]',
    '[2001:0000:4136:e378:8000:63bf:3fff:fdd2]',
    '[2001:db8::1]',
    '[2001:0db8:85a3::8a2e:0370:7334]',
    '[100::1]',
    '[0100:0:0:0:ffff::1]',
  ];
  for (const host of blockedIpv6) {
    assert.equal(isBlockedModelsDevHost(host), true, `expected ${host} to be blocked`);
    const check = validateModelsDevRedirectUrl(`https://${host}/api.json`);
    assert.equal(check.ok, false, `redirect to ${host} must be blocked`);
  }

  // Legitimate public IPv6 must remain allowed
  assert.equal(isBlockedModelsDevHost('[2606:4700:4700::1111]'), false);
  assert.equal(isBlockedModelsDevHost('[2001:4860:4860::8888]'), false);
  assert.equal(isBlockedModelsDevHost('[64:ff9b:2::1]'), false);

  // Newly added internal domain suffixes
  const blockedDomains = [
    'metadata.google.internal',
    'metadata.google.internal.',
    'service.internal',
    'internal',
    'router.home.arpa',
    'home.arpa',
    'home.arpa.',
  ];
  for (const host of blockedDomains) {
    assert.equal(isBlockedModelsDevHost(host), true, `expected ${host} to be blocked`);
    const check = validateModelsDevRedirectUrl(`https://${host}/api.json`);
    assert.equal(check.ok, false, `redirect to ${host} must be blocked`);
  }

  // Public domains must remain allowed
  assert.equal(isBlockedModelsDevHost('models.dev'), false);
  assert.equal(isBlockedModelsDevHost('cdn.models.dev'), false);
  assert.equal(isBlockedModelsDevHost('internal.example.com'), false);
});

test('resolveAndValidateModelsDevHost checks every DNS record returned by dns.lookup({ all: true })', async () => {
  const seenCalls = [];
  const valid = await resolveAndValidateModelsDevHost('models.dev', {
    dnsLookup: async (host, opts) => {
      seenCalls.push({ host, opts });
      return [
        { address: '104.21.10.20', family: 4 },
        { address: '2606:4700:3030::6815:a14', family: 6 },
      ];
    },
  });
  assert.deepEqual(seenCalls, [{ host: 'models.dev', opts: { all: true } }]);
  assert.equal(valid.hostname, 'models.dev');
  assert.deepEqual(valid.pinned, { address: '104.21.10.20', family: 4 });
  assert.equal(valid.addresses.length, 2);

  // Mixed public + private DNS records must be rejected as a whole
  await assert.rejects(
    () =>
      resolveAndValidateModelsDevHost('dual.example.com', {
        dnsLookup: async () => [
          { address: '104.21.10.20', family: 4 },
          { address: '10.0.0.5', family: 4 },
        ],
      }),
    /blocked resolved IP address/i,
  );

  // Blocked IPv4 / IPv6 records (metadata, TEST-NET, NAT64, Teredo, discard) must be rejected
  for (const badRecord of [
    { address: '127.0.0.1', family: 4 },
    { address: '169.254.169.254', family: 4 },
    { address: '198.18.0.1', family: 4 },
    { address: '203.0.113.9', family: 4 },
    { address: '::1', family: 6 },
    { address: '64:ff9b::7f00:1', family: 6 },
    { address: '2002:7f00:1::1', family: 6 },
    { address: '2001:db8::1', family: 6 },
    { address: '100::1', family: 6 },
  ]) {
    await assert.rejects(
      () =>
        resolveAndValidateModelsDevHost('rebind.example.com', {
          dnsLookup: async () => [badRecord],
        }),
      /blocked resolved IP address/i,
    );
  }

  // Empty DNS response must be rejected
  await assert.rejects(
    () =>
      resolveAndValidateModelsDevHost('empty.example.com', {
        dnsLookup: async () => [],
      }),
    /no addresses/i,
  );
});

test('ensureModelsDevCatalog pins validated IP with TLS SNI servername across initial request and redirects', async () => {
  resetModelsDevCatalogForTest();
  const tempHome = mkdtempSync(join(tmpdir(), 'gbridge-models-r41-pin-'));

  try {
    const dnsCalls = [];
    const reqLog = [];

    const cat = await ensureModelsDevCatalog({
      forceRefresh: true,
      dshHome: tempHome,
      dnsLookup: async (host, opts) => {
        dnsCalls.push({ host, opts });
        if (host === 'models.dev') {
          return [{ address: '104.21.1.2', family: 4 }];
        }
        if (host === 'cdn.models.dev') {
          return [{ address: '104.21.2.9', family: 4 }];
        }
        throw new Error(`unexpected DNS lookup: ${host}`);
      },
      httpsRequest: makeMockHttpsRequest((reqOptions) => {
        reqLog.push({
          hostname: reqOptions.hostname,
          port: reqOptions.port,
          family: reqOptions.family,
          path: reqOptions.path,
          servername: reqOptions.servername,
          hostHeader: reqOptions.headers?.host,
          hasCustomLookup: typeof reqOptions.lookup === 'function',
        });

        // Verify custom lookup callback always returns the pinned IP without re-resolving DNS
        let pinnedLookupResult = null;
        reqOptions.lookup('models.dev', { all: true }, (_err, list) => {
          pinnedLookupResult = list;
        });
        assert.deepEqual(pinnedLookupResult, [
          { address: reqOptions.hostname, family: reqOptions.family },
        ]);

        if (reqLog.length === 1) {
          return {
            status: 302,
            headers: { location: 'https://cdn.models.dev/v2/api.json' },
            body: 'redirecting',
          };
        }
        return {
          status: 200,
          headers: { 'content-type': 'application/json; charset=utf-8' },
          body: JSON.stringify(SAMPLE_CATALOG_JSON),
        };
      }),
    });

    assert.equal(cat.source, 'models.dev');
    assert.ok(lookupModelSpecFromCatalog(cat, 'r41-security-model'));
    assert.deepEqual(dnsCalls, [
      { host: 'models.dev', opts: { all: true } },
      { host: 'cdn.models.dev', opts: { all: true } },
    ]);
    assert.deepEqual(reqLog, [
      {
        hostname: '104.21.1.2',
        port: 443,
        family: 4,
        path: '/api.json',
        servername: 'models.dev',
        hostHeader: 'models.dev',
        hasCustomLookup: true,
      },
      {
        hostname: '104.21.2.9',
        port: 443,
        family: 4,
        path: '/v2/api.json',
        servername: 'cdn.models.dev',
        hostHeader: 'cdn.models.dev',
        hasCustomLookup: true,
      },
    ]);
  } finally {
    resetModelsDevCatalogForTest();
    rmSync(tempHome, { recursive: true, force: true });
  }
});

test('ensureModelsDevCatalog blocks domain-based SSRF / DNS rebinding on initial fetch and redirect hops', async () => {
  resetModelsDevCatalogForTest();
  const emptyHome = mkdtempSync(join(tmpdir(), 'gbridge-models-r41-ssrf-'));

  try {
    // 1. Initial host resolves to loopback -> httpsRequest must NEVER be called
    let initialReqCount = 0;
    const catInitialBlocked = await ensureModelsDevCatalog({
      forceRefresh: true,
      dshHome: emptyHome,
      dnsLookup: async () => [{ address: '127.0.0.1', family: 4 }],
      httpsRequest: makeMockHttpsRequest(() => {
        initialReqCount += 1;
        return { status: 200, headers: { 'content-type': 'application/json' }, body: '{}' };
      }),
    });
    assert.equal(initialReqCount, 0, 'must not open TCP/TLS connection when DNS resolves to blocked IP');
    assert.equal(catInitialBlocked.source, 'builtin-fallback');

    // 2. Redirect target domain resolves to cloud metadata IP -> blocked before second httpsRequest
    resetModelsDevCatalogForTest();
    let hopReqCount = 0;
    const catRedirectBlocked = await ensureModelsDevCatalog({
      forceRefresh: true,
      dshHome: emptyHome,
      dnsLookup: async (host) => {
        if (host === 'models.dev') return [{ address: '104.21.1.2', family: 4 }];
        if (host === 'rebind.attacker.example') return [{ address: '169.254.169.254', family: 4 }];
        throw new Error(`unexpected lookup: ${host}`);
      },
      httpsRequest: makeMockHttpsRequest(() => {
        hopReqCount += 1;
        if (hopReqCount === 1) {
          return {
            status: 302,
            headers: { location: 'https://rebind.attacker.example/latest/meta-data/' },
            body: '',
          };
        }
        throw new Error('must never send HTTPS request to DNS-rebound metadata IP');
      }),
    });
    assert.equal(hopReqCount, 1, 'redirect hop resolving to metadata IP must be blocked before httpsRequest');
    assert.equal(catRedirectBlocked.source, 'builtin-fallback');

    // 3. Direct pinned fetcher rejects non-HTTPS or internal hostname before DNS lookup
    let dnsCalled = false;
    const pinnedFetcher = createPinnedModelsDevFetcher({
      dnsLookup: async () => {
        dnsCalled = true;
        return [{ address: '104.21.1.2', family: 4 }];
      },
      httpsRequest: makeMockHttpsRequest(() => {
        throw new Error('must not reach httpsRequest');
      }),
    });
    await assert.rejects(
      () => pinnedFetcher('https://metadata.google.internal/computeMetadata/v1/'),
      /blocked/i,
    );
    assert.equal(dnsCalled, false);
  } finally {
    resetModelsDevCatalogForTest();
    rmSync(emptyHome, { recursive: true, force: true });
  }
});

test('tryLoadDiskCache rejects symlinks, non-regular files, and oversized cache files', () => {
  const tempDir = mkdtempSync(join(tmpdir(), 'gbridge-models-r41-load-'));
  try {
    const validSpecs = parseModelsDevCatalog(SAMPLE_CATALOG_JSON);
    const validPayload = JSON.stringify({ v: 1, savedAt: Date.now(), specs: validSpecs });

    // 1. Regular file within size limit loads cleanly
    const regularFile = join(tempDir, 'regular-cache.json');
    writeFileSync(regularFile, validPayload, 'utf8');
    const loaded = tryLoadDiskCache(regularFile);
    assert.ok(loaded);
    assert.equal(loaded.source, 'disk-cache');
    assert.ok(lookupModelSpecFromCatalog(loaded, 'r41-security-model'));

    // 2. Symlink pointing to valid cache JSON must be rejected
    const symlinkFile = join(tempDir, 'symlink-cache.json');
    symlinkSync(regularFile, symlinkFile);
    assert.equal(tryLoadDiskCache(symlinkFile), null, 'symlink disk cache must be rejected');

    // 3. Directory at cache path (non-regular file) must be rejected
    const dirAsCache = join(tempDir, 'dir-cache.json');
    mkdirSync(dirAsCache);
    assert.equal(tryLoadDiskCache(dirAsCache), null, 'directory at cache path must be rejected');

    // 4. Oversized file (> MODELS_DEV_MAX_RESPONSE_BYTES) must be rejected without reading
    const oversizedFile = join(tempDir, 'oversized-cache.json');
    writeFileSync(oversizedFile, validPayload, 'utf8');
    truncateSync(oversizedFile, MODELS_DEV_MAX_RESPONSE_BYTES + 1);
    assert.equal(tryLoadDiskCache(oversizedFile), null, 'oversized disk cache must be rejected');
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
});

test('persistDiskCacheAsync creates 0o600 temp file safely and refuses to overwrite symlinks', async () => {
  const tempDir = mkdtempSync(join(tmpdir(), 'gbridge-models-r41-persist-'));
  try {
    const specs = parseModelsDevCatalog(SAMPLE_CATALOG_JSON);

    // 1. Normal persistence writes regular 0o600 file and leaves no temp files behind
    const normalCache = join(tempDir, 'normal', MODELS_DEV_CACHE_FILENAME);
    await persistDiskCacheAsync(normalCache, specs);
    assert.equal(existsSync(normalCache), true);
    const st = lstatSync(normalCache);
    assert.equal(st.isSymbolicLink(), false);
    assert.equal(st.isFile(), true);
    if (process.platform !== 'win32') {
      assert.equal(st.mode & 0o777, 0o600, 'persisted cache file must have 0o600 permissions');
    }
    const leftovers = readdirSync(join(tempDir, 'normal')).filter((f) => f.includes('.tmp.'));
    assert.deepEqual(leftovers, [], 'no leftover temp files should remain');
    const loaded = tryLoadDiskCache(normalCache);
    assert.ok(loaded);
    assert.ok(lookupModelSpecFromCatalog(loaded, 'r41-security-model'));

    // 2. Pre-existing symlink at cacheFile must NOT be overwritten, target stays intact, temp file cleaned up
    const victimDir = join(tempDir, 'symlink-case');
    mkdirSync(victimDir, { recursive: true });
    const victimTarget = join(tempDir, 'victim.txt');
    writeFileSync(victimTarget, 'DO_NOT_OVERWRITE', 'utf8');
    const symlinkCache = join(victimDir, MODELS_DEV_CACHE_FILENAME);
    symlinkSync(victimTarget, symlinkCache);

    await persistDiskCacheAsync(symlinkCache, specs);

    assert.equal(lstatSync(symlinkCache).isSymbolicLink(), true, 'symlink must not be replaced');
    assert.equal(readFileSync(victimTarget, 'utf8'), 'DO_NOT_OVERWRITE', 'symlink target must remain untouched');
    const symlinkLeftovers = readdirSync(victimDir).filter((f) => f.includes('.tmp.'));
    assert.deepEqual(symlinkLeftovers, [], 'temp file must be unlinked after symlink refusal');

    // 3. Pre-existing directory at cacheFile must also be refused cleanly
    const dirCaseRoot = join(tempDir, 'dir-case');
    const dirTarget = join(dirCaseRoot, MODELS_DEV_CACHE_FILENAME);
    mkdirSync(dirTarget, { recursive: true });
    await persistDiskCacheAsync(dirTarget, specs);
    assert.equal(statSync(dirTarget).isDirectory(), true);
    const dirLeftovers = readdirSync(dirCaseRoot).filter((f) => f.includes('.tmp.'));
    assert.deepEqual(dirLeftovers, []);
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
});
