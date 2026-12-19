import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { gzipSync } from 'node:zlib';
import { createPluginAutoUpdater, validateRedirectTargetUrl, validateReleaseAssetUrl } from '../lib/plugin-auto-update.js';

function createDesktopFixtures({ prevTgzPath = '' } = {}) {
  const pmOps = [];
  const pluginManager = {
    listBundles: async () => [
      {
        name: 'dsh-gbridge',
        version: '0.2.11',
        installed: true,
        enabled: true,
        availability: 'profile',
        removable: true,
        update: 'tarball',
        ...(prevTgzPath ? { source: prevTgzPath } : {}),
      },
    ],
    removeBundle: async (name) => {
      pmOps.push(['removeBundle', name]);
      return { application: 'applied' };
    },
    installBundle: async (spec, opts) => {
      pmOps.push(['installBundle', spec, Boolean(opts?.enabled)]);
      return { application: 'applied' };
    },
  };
  const hub = {
    activeTurns: new Map(),
    pendingTurnEndTimers: new Map(),
    pendingInteractions: new Map(),
    publish() {},
  };
  const ctx = {
    get(key) {
      if (key === 'profileContext') return { name: 'desktop' };
      if (key === 'pluginManager') return pluginManager;
      if (key === 'hmr') return { active: true };
      return undefined;
    },
  };
  return { ctx, hub, pluginManager, pmOps };
}

function makeReleasePayload({ version = '0.2.12', sha256, tag = 'v1.9.1' }) {
  return {
    tag_name: tag,
    body: `Release notes\n<!-- grassbag-pc-gbridge-v1 version=${version} sha256=${sha256} -->`,
    assets: [
      {
        name: 'dsh-gbridge.tgz',
        browser_download_url: `https://github.com/moduqishi/grassbag/releases/download/${tag}/dsh-gbridge.tgz`,
      },
      {
        name: 'SHA256SUMS.txt',
        browser_download_url: `https://github.com/moduqishi/grassbag/releases/download/${tag}/SHA256SUMS.txt`,
      },
    ],
  };
}

test('plugin-auto-update: full-lifecycle timeout aborts hanging body after headers and releases inFlightCheck & inFlightApply locks', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-timeout-'));
  try {
    const tgzBytes = gzipSync(Buffer.from('gbridge-0.2.12-valid-payload', 'utf8'));
    const validSha = createHash('sha256').update(tgzBytes).digest('hex');
    const releasePayload = makeReleasePayload({ version: '0.2.12', sha256: validSha });

    let mode = 'hang-release-body';
    let releaseBodyCanceled = false;
    let releaseSignalAborted = false;
    let tarballBodyCanceled = false;
    let tarballSignalAborted = false;

    const mockFetch = async (url, init = {}) => {
      const u = String(url);
      if (u.endsWith('/releases/latest')) {
        if (mode === 'hang-release-body') {
          init.signal?.addEventListener('abort', () => {
            releaseSignalAborted = true;
          });
          // Headers return immediately (HTTP 200), but the body stream never closes.
          const hangingStream = new ReadableStream({
            start() {},
            cancel() {
              releaseBodyCanceled = true;
            },
          });
          return new Response(hangingStream, {
            status: 200,
            headers: { 'content-type': 'application/json' },
          });
        }
        return new Response(JSON.stringify(releasePayload), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        });
      }
      if (u.endsWith('/SHA256SUMS.txt')) {
        return new Response(`${validSha}  dsh-gbridge.tgz\n`, { status: 200 });
      }
      if (u.endsWith('/dsh-gbridge.tgz')) {
        if (mode === 'hang-tarball-body') {
          init.signal?.addEventListener('abort', () => {
            tarballSignalAborted = true;
          });
          const hangingTarball = new ReadableStream({
            start(controller) {
              // Emit partial gzip header bytes and then hang forever.
              controller.enqueue(new Uint8Array([0x1f, 0x8b, 0x08]));
            },
            cancel() {
              tarballBodyCanceled = true;
            },
          });
          return new Response(hangingTarball, {
            status: 200,
            headers: { 'content-type': 'application/octet-stream' },
          });
        }
        return new Response(tgzBytes, {
          status: 200,
          headers: { 'content-type': 'application/octet-stream' },
        });
      }
      return new Response('not found', { status: 404 });
    };

    const { ctx, hub } = createDesktopFixtures();
    const updater = createPluginAutoUpdater({
      ctx,
      hub,
      bridgeVersion: '0.2.11',
      dshHome,
      releaseApiUrls: ['https://example.invalid/releases/latest'],
      fetchImpl: mockFetch,
      fetchTimeoutMs: 60,
      downloadTimeoutMs: 60,
      enableTimers: false,
    });

    try {
      // 1. Headers return immediately, JSON body hangs -> aborts within timeout & releases inFlightCheck
      const t0 = Date.now();
      const firstStatus = await updater.checkForUpdates();
      const elapsedCheckMs = Date.now() - t0;
      assert.ok(elapsedCheckMs < 1500, `hanging release body should abort quickly (took ${elapsedCheckMs}ms)`);
      assert.equal(firstStatus.phase, 'error');
      assert.match(String(firstStatus.lastError || ''), /timed out/i);
      assert.equal(releaseSignalAborted, true, 'AbortController signal must fire on hanging body');
      assert.equal(releaseBodyCanceled, true, 'hanging release body reader must be canceled');

      // 2. Subsequent check succeeds immediately (proving inFlightCheck lock was released)
      mode = 'ok';
      const secondStatus = await updater.checkForUpdates();
      assert.equal(secondStatus.phase, 'idle');
      assert.equal(secondStatus.lastError, null);
      assert.equal(secondStatus.bridgeUpdate.updateAvailable, true);
      assert.equal(secondStatus.bridgeUpdate.latestVersion, '0.2.12');

      // 3. Tarball download headers return immediately, body hangs -> aborts & releases inFlightApply
      mode = 'hang-tarball-body';
      const t1 = Date.now();
      await assert.rejects(
        () => updater.applyUpdates({ target: 'bridge' }),
        /timed out/i,
      );
      const elapsedApplyMs = Date.now() - t1;
      assert.ok(elapsedApplyMs < 1500, `hanging tarball body should abort quickly (took ${elapsedApplyMs}ms)`);
      assert.equal(tarballSignalAborted, true, 'AbortController signal must fire on hanging tarball');
      assert.equal(tarballBodyCanceled, true, 'hanging tarball reader must be canceled');

      // 4. Subsequent apply succeeds immediately (proving inFlightApply lock was released)
      mode = 'ok';
      const applyRes = await updater.applyUpdates({ target: 'bridge' });
      assert.equal(applyRes.ok, true);
      assert.equal(applyRes.bridge.ok, true);
    } finally {
      updater.dispose();
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('plugin-auto-update: streaming byte hard limits reject oversized text/JSON (>2 MiB) and tarball (>32 MiB) early without reading full body', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-oom-'));
  try {
    const validTgz = gzipSync(Buffer.from('small-valid-tarball', 'utf8'));
    const validSha = createHash('sha256').update(validTgz).digest('hex');
    const releasePayload = makeReleasePayload({ version: '0.2.12', sha256: validSha });

    let mode = 'oversize-sums-stream';
    let sumsChunksPulled = 0;
    let sumsStreamCanceled = false;
    let tarballChunksPulled = 0;
    let tarballStreamCanceled = false;
    let clChunksPulled = 0;

    const chunk256KiB = new Uint8Array(256 * 1024).fill(0x61); // 'a'
    const chunk1MiB = new Uint8Array(1024 * 1024).fill(0x42); // 'B'

    const mockFetch = async (url) => {
      const u = String(url);
      if (u.endsWith('/releases/latest')) {
        // Also exercise fallback response without body.getReader
        return {
          ok: true,
          status: 200,
          headers: new Headers({ 'content-type': 'application/json' }),
          json: async () => releasePayload,
        };
      }
      if (u.endsWith('/SHA256SUMS.txt')) {
        if (mode === 'oversize-sums-stream') {
          let emitted = 0;
          const bigTextStream = new ReadableStream({
            pull(controller) {
              emitted += 1;
              sumsChunksPulled = emitted;
              if (emitted > 30) {
                controller.close();
                return;
              }
              controller.enqueue(chunk256KiB);
            },
            cancel() {
              sumsStreamCanceled = true;
            },
          });
          // Intentionally omit Content-Length to verify streaming hard cap (2 MiB).
          return new Response(bigTextStream, { status: 200 });
        }
        return new Response(`${validSha}  dsh-gbridge.tgz\n`, { status: 200 });
      }
      if (u.endsWith('/dsh-gbridge.tgz')) {
        if (mode === 'oversize-tarball-content-length') {
          const neverReadStream = new ReadableStream({
            pull(controller) {
              clChunksPulled += 1;
              controller.enqueue(chunk1MiB);
            },
          }, { highWaterMark: 0 });
          return new Response(neverReadStream, {
            status: 200,
            headers: { 'content-length': String(64 * 1024 * 1024) },
          });
        }
        if (mode === 'oversize-tarball-stream') {
          let emitted = 0;
          const hugeTarballStream = new ReadableStream({
            pull(controller) {
              emitted += 1;
              tarballChunksPulled = emitted;
              if (emitted > 64) {
                controller.close();
                return;
              }
              controller.enqueue(chunk1MiB);
            },
            cancel() {
              tarballStreamCanceled = true;
            },
          });
          // Intentionally omit Content-Length to verify streaming 32 MiB cap stops early.
          return new Response(hugeTarballStream, { status: 200 });
        }
        return new Response(validTgz, { status: 200 });
      }
      return new Response('not found', { status: 404 });
    };

    const { ctx, hub } = createDesktopFixtures();
    const updater = createPluginAutoUpdater({
      ctx,
      hub,
      bridgeVersion: '0.2.11',
      dshHome,
      releaseApiUrls: ['https://example.invalid/releases/latest'],
      fetchImpl: mockFetch,
      enableTimers: false,
    });

    try {
      // 1. Streaming SHA256SUMS.txt over 2 MiB (no Content-Length) aborts early
      const st = await updater.checkForUpdates();
      assert.equal(st.phase, 'error');
      assert.match(String(st.lastError || ''), /exceeded limit/i);
      assert.equal(sumsStreamCanceled, true, 'oversized text stream must be canceled');
      assert.ok(
        sumsChunksPulled <= 12,
        `must abort right after crossing 2 MiB instead of reading all 30 chunks (pulled=${sumsChunksPulled})`,
      );

      // Switch sums to valid so bridgeUpdate is discovered
      mode = 'oversize-tarball-content-length';
      const okCheck = await updater.checkForUpdates();
      assert.equal(okCheck.phase, 'idle');
      assert.equal(okCheck.bridgeUpdate.updateAvailable, true);

      // 2. Content-Length > 32 MiB rejected before reading any stream chunk
      await assert.rejects(
        () => updater.applyUpdates({ target: 'bridge' }),
        /Content-Length.*exceeds limit/i,
      );
      assert.equal(clChunksPulled, 0, 'must reject excessive Content-Length before pulling body chunks');

      // 3. Streaming tarball > 32 MiB without Content-Length aborts early without reading 64 MiB
      mode = 'oversize-tarball-stream';
      await assert.rejects(
        () => updater.applyUpdates({ target: 'bridge' }),
        /exceeded limit/i,
      );
      assert.equal(tarballStreamCanceled, true, 'oversized tarball stream must be canceled');
      assert.ok(
        tarballChunksPulled >= 33 && tarballChunksPulled <= 36,
        `must abort immediately past 32 MiB without draining 64 chunks (pulled=${tarballChunksPulled})`,
      );
    } finally {
      updater.dispose();
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('plugin-auto-update: cache pruning strictly evicts oldest tarballs by mtimeMs rather than filename lexicographical order', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-mtime-'));
  try {
    const cacheDir = join(dshHome, 'cache', 'gbridge-updates');
    mkdirSync(cacheDir, { recursive: true });

    // Create three old cached tarballs whose lexicographical order is the EXACT OPPOSITE of their mtimeMs:
    // - zzzzzzzzzzzz.tgz is the OLDEST (lexicographically LAST) -> MUST be evicted
    // - mmmmmmmmmmmm.tgz is the MIDDLE -> MUST be evicted
    // - aaaaaaaaaaaa.tgz is the NEWEST old package (lexicographically FIRST) -> MUST be kept!
    const oldestName = 'dsh-gbridge-zzzzzzzzzzzz.tgz';
    const middleName = 'dsh-gbridge-mmmmmmmmmmmm.tgz';
    const newestPriorName = 'dsh-gbridge-aaaaaaaaaaaa.tgz';

    const oldestPath = join(cacheDir, oldestName);
    const middlePath = join(cacheDir, middleName);
    const newestPriorPath = join(cacheDir, newestPriorName);

    writeFileSync(oldestPath, gzipSync(Buffer.from('oldest-tarball', 'utf8')));
    writeFileSync(middlePath, gzipSync(Buffer.from('middle-tarball', 'utf8')));
    writeFileSync(newestPriorPath, gzipSync(Buffer.from('newest-prior-tarball', 'utf8')));

    const baseSec = Math.floor(Date.now() / 1000) - 300;
    utimesSync(oldestPath, baseSec, baseSec);
    utimesSync(middlePath, baseSec + 100, baseSec + 100);
    utimesSync(newestPriorPath, baseSec + 200, baseSec + 200);

    const newTgzBytes = gzipSync(Buffer.from('fresh-downloaded-0.2.12-tarball', 'utf8'));
    const newSha = createHash('sha256').update(newTgzBytes).digest('hex');
    const newCacheName = `dsh-gbridge-${newSha.slice(0, 12)}.tgz`;
    const releasePayload = makeReleasePayload({ version: '0.2.12', sha256: newSha });

    const mockFetch = async (url) => {
      const u = String(url);
      if (u.endsWith('/releases/latest')) {
        return new Response(JSON.stringify(releasePayload), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        });
      }
      if (u.endsWith('/SHA256SUMS.txt')) {
        return new Response(`${newSha}  dsh-gbridge.tgz\n`, { status: 200 });
      }
      if (u.endsWith('/dsh-gbridge.tgz')) {
        return new Response(newTgzBytes, { status: 200 });
      }
      return new Response('not found', { status: 404 });
    };

    const { ctx, hub } = createDesktopFixtures();
    const updater = createPluginAutoUpdater({
      ctx,
      hub,
      bridgeVersion: '0.2.11',
      dshHome,
      releaseApiUrls: ['https://example.invalid/releases/latest'],
      fetchImpl: mockFetch,
      enableTimers: false,
    });

    try {
      const checkRes = await updater.checkForUpdates();
      assert.equal(checkRes.bridgeUpdate.updateAvailable, true);

      const applyRes = await updater.applyUpdates({ target: 'bridge' });
      assert.equal(applyRes.ok, true);
      assert.equal(applyRes.bridge.ok, true);

      const remaining = readdirSync(cacheDir).sort();
      assert.deepEqual(
        remaining,
        [newestPriorName, newCacheName].sort(),
        'must retain only the newly staged tarball and the single newest prior tarball by mtimeMs',
      );
      assert.equal(existsSync(newestPriorPath), true, 'newest prior tarball (lexicographically first) must be kept');
      assert.equal(existsSync(oldestPath), false, 'oldest tarball (lexicographically last) must be evicted');
      assert.equal(existsSync(middlePath), false, 'middle-aged tarball must be evicted');
    } finally {
      updater.dispose();
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('plugin-auto-update: rejects untrusted/SSRF asset URLs from mirrors while allowing official GitHub HTTPS release hosts', async () => {
  // Direct unit checks on validateReleaseAssetUrl
  assert.equal(
    validateReleaseAssetUrl('https://github.com/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz').ok,
    true,
  );
  assert.equal(
    validateReleaseAssetUrl('https://objects.githubusercontent.com/github-production-release-asset-2e65be/1234/asset?sig=abc').ok,
    true,
  );
  assert.equal(
    validateReleaseAssetUrl('https://release-assets.githubusercontent.com/github-production-release-asset/1234/asset').ok,
    true,
  );

  const rejectedUrls = [
    '',
    'not-a-url',
    'http://github.com/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz',
    'http://127.0.0.1:8080/SHA256SUMS.txt',
    'http://169.254.169.254/latest/meta-data/',
    'https://evil.example/dsh-gbridge.tgz',
    'https://github.com.evil.com/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz',
    'https://raw.githubusercontent.com/attacker/evil/main/dsh-gbridge.tgz',
    'https://github.com/attacker/evil/releases/download/v1.0.0/dsh-gbridge.tgz',
    'https://github.com/moduqishi/grassbag/releases/download/v1/../../../../attacker/evil/releases/download/v1/dsh-gbridge.tgz',
    'https://github.com@evil.example/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz',
    'https://github.com:8443/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz',
    'https://github.com/moduqishi/grassbag/releases/download/',
    'https://objects.githubusercontent.com/',
  ];
  for (const bad of rejectedUrls) {
    assert.equal(
      validateReleaseAssetUrl(bad, 'moduqishi/grassbag').ok,
      false,
      `expected URL to be rejected: ${bad}`,
    );
  }

  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-url-guard-'));
  try {
    const validTgz = gzipSync(Buffer.from('gbridge-0.2.12-official-cdn', 'utf8'));
    const validSha = createHash('sha256').update(validTgz).digest('hex');

    let payload = null;
    const fetchedUrls = [];
    const mockFetch = async (url) => {
      const u = String(url);
      fetchedUrls.push(u);
      if (u.endsWith('/releases/latest')) {
        return new Response(JSON.stringify(payload), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        });
      }
      if (u.includes('SHA256SUMS')) {
        return new Response(`${validSha}  dsh-gbridge.tgz\n`, { status: 200 });
      }
      if (u.includes('dsh-gbridge.tgz') || u.includes('github-production-release-asset')) {
        return new Response(validTgz, { status: 200 });
      }
      return new Response('not found', { status: 404 });
    };

    const { ctx, hub } = createDesktopFixtures();
    const updater = createPluginAutoUpdater({
      ctx,
      hub,
      bridgeVersion: '0.2.11',
      dshHome,
      releaseApiUrls: ['https://example.invalid/releases/latest'],
      fetchImpl: mockFetch,
      enableTimers: false,
    });

    try {
      // 1. Poisoned SHA256SUMS.txt URL pointing to third-party domain must be rejected without fetching it
      payload = {
        tag_name: 'v1.9.2',
        body: `<!-- grassbag-pc-gbridge-v1 version=0.2.12 sha256=${validSha} -->`,
        assets: [
          {
            name: 'dsh-gbridge.tgz',
            browser_download_url: 'https://github.com/moduqishi/grassbag/releases/download/v1.9.2/dsh-gbridge.tgz',
          },
          {
            name: 'SHA256SUMS.txt',
            browser_download_url: 'https://evil.example/SHA256SUMS.txt',
          },
        ],
      };
      fetchedUrls.length = 0;
      const badSumsStatus = await updater.checkForUpdates();
      assert.equal(badSumsStatus.phase, 'error');
      assert.match(String(badSumsStatus.lastError || ''), /untrusted.*download url/i);
      assert.equal(
        fetchedUrls.some((u) => u.includes('evil.example')),
        false,
        'must never fetch untrusted SHA256SUMS.txt host',
      );

      // 2. Poisoned .tgz URL (SSRF loopback) must be rejected before fetching SHA256SUMS.txt or .tgz
      payload = {
        tag_name: 'v1.9.2',
        body: `<!-- grassbag-pc-gbridge-v1 version=0.2.12 sha256=${validSha} -->`,
        assets: [
          {
            name: 'dsh-gbridge.tgz',
            browser_download_url: 'http://127.0.0.1:9999/dsh-gbridge.tgz',
          },
          {
            name: 'SHA256SUMS.txt',
            browser_download_url: 'https://github.com/moduqishi/grassbag/releases/download/v1.9.2/SHA256SUMS.txt',
          },
        ],
      };
      fetchedUrls.length = 0;
      const badTgzStatus = await updater.checkForUpdates();
      assert.equal(badTgzStatus.phase, 'error');
      assert.match(String(badTgzStatus.lastError || ''), /untrusted.*download url/i);
      assert.deepEqual(
        fetchedUrls,
        ['https://example.invalid/releases/latest'],
        'must reject untrusted tgz URL before fetching SHA256SUMS.txt or loopback target',
      );

      // 3. Official GitHub release asset CDN hosts succeed end-to-end
      payload = {
        tag_name: 'v1.9.2',
        body: `<!-- grassbag-pc-gbridge-v1 version=0.2.12 sha256=${validSha} -->`,
        assets: [
          {
            name: 'dsh-gbridge.tgz',
            browser_download_url: 'https://objects.githubusercontent.com/github-production-release-asset-2e65be/999/dsh-gbridge.tgz',
          },
          {
            name: 'SHA256SUMS.txt',
            browser_download_url: 'https://release-assets.githubusercontent.com/github-production-release-asset/999/SHA256SUMS.txt',
          },
        ],
      };
      const okStatus = await updater.checkForUpdates();
      assert.equal(okStatus.phase, 'idle');
      assert.equal(okStatus.bridgeUpdate.updateAvailable, true);
      const applyRes = await updater.applyUpdates({ target: 'bridge' });
      assert.equal(applyRes.ok, true);
      assert.equal(applyRes.bridge.ok, true);
    } finally {
      updater.dispose();
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('plugin-auto-update: dispose() cancels pending detached HMR swap timer and prevents post-dispose hot-swap', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-hmr-dispose-'));
  try {
    const validTgz = gzipSync(Buffer.from('gbridge-0.2.12-hmr-dispose', 'utf8'));
    const validSha = createHash('sha256').update(validTgz).digest('hex');
    const releasePayload = makeReleasePayload({ version: '0.2.12', sha256: validSha });

    const mockFetch = async (url) => {
      const u = String(url);
      if (u.endsWith('/releases/latest')) {
        return new Response(JSON.stringify(releasePayload), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        });
      }
      if (u.endsWith('/SHA256SUMS.txt')) {
        return new Response(`${validSha}  dsh-gbridge.tgz\n`, { status: 200 });
      }
      if (u.endsWith('/dsh-gbridge.tgz')) {
        return new Response(validTgz, { status: 200 });
      }
      return new Response('not found', { status: 404 });
    };

    const { ctx, hub, pmOps } = createDesktopFixtures();
    const updater = createPluginAutoUpdater({
      ctx,
      hub,
      bridgeVersion: '0.2.11',
      dshHome,
      releaseApiUrls: ['https://example.invalid/releases/latest'],
      fetchImpl: mockFetch,
      enableTimers: false,
    });

    try {
      const checkRes = await updater.checkForUpdates();
      assert.equal(checkRes.bridgeUpdate.updateAvailable, true);

      // Schedule detached HMR swap (detachDelayMs = 60ms) and immediately dispose before it fires
      const applyRes = await updater.applyUpdates({ target: 'bridge', detachBridgeSwap: true });
      assert.equal(applyRes.ok, true);
      assert.equal(applyRes.bridge.scheduled, true);
      assert.equal(applyRes.bridge.application, 'reloading');

      updater.dispose();

      // Wait past detachDelayMs (60ms) to confirm the timer was cleared and executeSwap never ran
      await new Promise((r) => setTimeout(r, 150));
      assert.deepEqual(pmOps, [], 'removeBundle/installBundle must not run after dispose()');
    } finally {
      updater.dispose();
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('plugin-auto-update: downloadAndVerifyBridgeTarball cleans up .tmp.* file when renameSync fails', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-tmp-cleanup-'));
  try {
    const validTgz = gzipSync(Buffer.from('gbridge-0.2.12-tmp-cleanup', 'utf8'));
    const validSha = createHash('sha256').update(validTgz).digest('hex');
    const releasePayload = makeReleasePayload({ version: '0.2.12', sha256: validSha });

    // Pre-create finalPath as a directory so writeFileSync(tmpPath) succeeds and renameSync(tmpPath, finalPath) throws EISDIR
    const cacheDir = join(dshHome, 'cache', 'gbridge-updates');
    const blockingDirPath = join(cacheDir, `dsh-gbridge-${validSha.slice(0, 12)}.tgz`);
    mkdirSync(blockingDirPath, { recursive: true });

    const mockFetch = async (url) => {
      const u = String(url);
      if (u.endsWith('/releases/latest')) {
        return new Response(JSON.stringify(releasePayload), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        });
      }
      if (u.endsWith('/SHA256SUMS.txt')) {
        return new Response(`${validSha}  dsh-gbridge.tgz\n`, { status: 200 });
      }
      if (u.endsWith('/dsh-gbridge.tgz')) {
        return new Response(validTgz, { status: 200 });
      }
      return new Response('not found', { status: 404 });
    };

    const { ctx, hub } = createDesktopFixtures();
    const updater = createPluginAutoUpdater({
      ctx,
      hub,
      bridgeVersion: '0.2.11',
      dshHome,
      releaseApiUrls: ['https://example.invalid/releases/latest'],
      fetchImpl: mockFetch,
      enableTimers: false,
    });

    try {
      const checkRes = await updater.checkForUpdates();
      assert.equal(checkRes.bridgeUpdate.updateAvailable, true);

      await assert.rejects(
        () => updater.applyUpdates({ target: 'bridge' }),
        (err) => Boolean(err && typeof err.code === 'string'),
      );

      const leftoverTmpFiles = readdirSync(cacheDir).filter((f) => f.includes('.tmp.'));
      assert.deepEqual(leftoverTmpFiles, [], 'must clean up .tmp.* file when renameSync fails');
    } finally {
      updater.dispose();
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});

test('plugin-auto-update: validateRedirectTargetUrl enforces HTTPS, no credentials/non-default port, blocks loopback/private/link-local/IPv6-mapped IPs, and allows trusted hosts', () => {
  const base = 'https://github.com/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz';

  const allowedCases = [
    ['https://objects.githubusercontent.com/github-production-release-asset-2e65be/1234/dsh-gbridge.tgz', base],
    ['https://release-assets.githubusercontent.com/github-production-release-asset/1234/dsh-gbridge.tgz', base],
    ['https://github-releases.githubusercontent.com/1234/dsh-gbridge.tgz', base],
    ['https://github.com/moduqishi/grassbag/releases/download/v1.9.2/dsh-gbridge.tgz', base],
    ['https://api.github.com/repos/moduqishi/grassbag/releases/latest', base],
    ['https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz', base],
    ['https://objects.githubusercontent.com:443/github-production-release-asset/1234/dsh-gbridge.tgz', base],
    ['/github-production-release-asset/999/dsh-gbridge.tgz', 'https://objects.githubusercontent.com/old'],
  ];
  for (const [loc, cur] of allowedCases) {
    const res = validateRedirectTargetUrl(loc, cur);
    assert.equal(res.ok, true, `expected redirect to be allowed: ${loc} (reason: ${res.reason})`);
  }

  const rejectedCases = [
    ['', base, /missing redirect Location/i],
    [null, base, /missing redirect Location/i],
    ['http://objects.githubusercontent.com/asset', base, /non-HTTPS/i],
    ['http://github.com/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz', base, /non-HTTPS/i],
    ['file:///etc/passwd', base, /non-HTTPS/i],
    ['https://user:pass@objects.githubusercontent.com/asset', base, /credentials/i],
    ['https://token@github.com/asset', base, /credentials/i],
    ['https://objects.githubusercontent.com:8443/asset', base, /non-default port/i],
    ['https://github.com:80/asset', base, /non-default port/i],
    ['https://localhost/secret', base, /loopback|private|link-local/i],
    ['https://sub.localhost/secret', base, /loopback|private|link-local/i],
    ['https://localhost./secret', base, /loopback|private|link-local/i],
    ['https://127.0.0.1/secret', base, /loopback|private|link-local/i],
    ['https://127.255.0.1/secret', base, /loopback|private|link-local/i],
    ['https://169.254.169.254/latest/meta-data/', base, /loopback|private|link-local/i],
    ['https://0.0.0.0/secret', base, /loopback|private|link-local/i],
    ['https://10.0.0.1/internal', base, /loopback|private|link-local/i],
    ['https://172.16.0.1/internal', base, /loopback|private|link-local/i],
    ['https://172.31.255.254/internal', base, /loopback|private|link-local/i],
    ['https://192.168.1.1/internal', base, /loopback|private|link-local/i],
    ['https://[::]/secret', base, /loopback|private|link-local/i],
    ['https://[::1]/secret', base, /loopback|private|link-local/i],
    ['https://[fe80::1]/secret', base, /loopback|private|link-local/i],
    ['https://[fc00::1]/secret', base, /loopback|private|link-local/i],
    ['https://[fd12:3456::1]/secret', base, /loopback|private|link-local/i],
    ['https://[::ffff:127.0.0.1]/secret', base, /loopback|private|link-local/i],
    ['https://[::ffff:169.254.169.254]/latest/meta-data/', base, /loopback|private|link-local/i],
    ['https://[::ffff:10.0.0.1]/internal', base, /loopback|private|link-local/i],
    ['https://[::ffff:172.16.0.1]/internal', base, /loopback|private|link-local/i],
    ['https://[::ffff:192.168.1.1]/internal', base, /loopback|private|link-local/i],
    ['https://[::ffff:0.0.0.0]/internal', base, /loopback|private|link-local/i],
    ['https://evil.example/dsh-gbridge.tgz', base, /untrusted redirect host/i],
    ['//evil.example/dsh-gbridge.tgz', base, /untrusted redirect host/i],
    ['https://raw.githubusercontent.com/attacker/evil/main/dsh-gbridge.tgz', base, /untrusted redirect host/i],
  ];
  for (const [loc, cur, pattern] of rejectedCases) {
    const res = validateRedirectTargetUrl(loc, cur);
    assert.equal(res.ok, false, `expected redirect to be rejected: ${loc}`);
    assert.match(String(res.reason || ''), pattern, `unexpected reason for ${loc}: ${res.reason}`);
  }
});

test('plugin-auto-update: fetchWithTimeout uses redirect manual, cancels redirect streams, blocks SSRF/downgrade/loop, and falls back on malicious mirror redirect', async () => {
  const dshHome = mkdtempSync(join(tmpdir(), 'gb-autoupdate-redirect-'));
  try {
    const validTgz = gzipSync(Buffer.from('gbridge-0.2.12-redirect-verified', 'utf8'));
    const validSha = createHash('sha256').update(validTgz).digest('hex');
    const releasePayload = makeReleasePayload({ version: '0.2.12', sha256: validSha });

    const makeRedirectResponse = (location, onCancel) => {
      const body = new ReadableStream({
        start() {},
        cancel() {
          onCancel?.();
        },
      });
      return new Response(body, {
        status: 302,
        headers: { location },
      });
    };

    // 1. Block malicious 302 targets (HTTP downgrade, loopback, metadata, credentials, private IP, IPv4-mapped IPv6)
    const maliciousTargets = [
      { label: 'http downgrade', location: 'http://objects.githubusercontent.com/releases/latest', pattern: /non-HTTPS/i },
      { label: 'loopback 127.0.0.1', location: 'https://127.0.0.1/latest', pattern: /loopback|private|link-local/i },
      { label: 'cloud metadata 169.254.169.254', location: 'https://169.254.169.254/latest/meta-data/', pattern: /loopback|private|link-local/i },
      { label: 'credentials in URL', location: 'https://user:pass@objects.githubusercontent.com/latest', pattern: /credentials/i },
      { label: 'private IP 10.0.0.1', location: 'https://10.0.0.1/internal', pattern: /loopback|private|link-local/i },
      { label: 'private IP 192.168.1.1', location: 'https://192.168.1.1/internal', pattern: /loopback|private|link-local/i },
      { label: 'IPv4-mapped IPv6 loopback', location: 'https://[::ffff:127.0.0.1]/secret', pattern: /loopback|private|link-local/i },
    ];

    for (const tc of maliciousTargets) {
      const seenUrls = [];
      const seenRedirectModes = [];
      let redirectBodyCanceled = false;
      const mockFetch = async (url, init = {}) => {
        seenUrls.push(String(url));
        seenRedirectModes.push(init.redirect);
        if (String(url) === 'https://gh-proxy.com/https://api.github.com/repos/moduqishi/grassbag/releases/latest') {
          return makeRedirectResponse(tc.location, () => {
            redirectBodyCanceled = true;
          });
        }
        throw new Error(`unexpected fetch to blocked target: ${url}`);
      };

      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        releaseApiUrls: ['https://gh-proxy.com/https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
        fetchImpl: mockFetch,
        enableTimers: false,
      });
      try {
        const st = await updater.checkForUpdates();
        assert.equal(st.phase, 'error', `${tc.label}: must fail`);
        assert.match(String(st.lastError || ''), tc.pattern, `${tc.label}: unexpected error ${st.lastError}`);
        assert.deepEqual(seenRedirectModes, ['manual'], `${tc.label}: must pass redirect: 'manual'`);
        assert.equal(seenUrls.length, 1, `${tc.label}: must never follow blocked redirect target`);
        assert.equal(redirectBodyCanceled, true, `${tc.label}: must cancel redirect response body stream`);
      } finally {
        updater.dispose();
      }
    }

    // 2. Reject redirect chains exceeding maxRedirects (5 hops)
    {
      let hops = 0;
      let canceledStreams = 0;
      const mockFetch = async (url, init = {}) => {
        assert.equal(init.redirect, 'manual');
        hops += 1;
        return makeRedirectResponse(
          `https://objects.githubusercontent.com/hop-${hops}`,
          () => { canceledStreams += 1; },
        );
      };

      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        releaseApiUrls: ['https://api.github.com/repos/moduqishi/grassbag/releases/latest'],
        fetchImpl: mockFetch,
        enableTimers: false,
      });
      try {
        const st = await updater.checkForUpdates();
        assert.equal(st.phase, 'error');
        assert.match(String(st.lastError || ''), /too many redirects/i);
        // Initial request + 5 followed hops = 6 total requests, then 6th 302 hits maxRedirects=5
        assert.equal(hops, 6, `expected exactly 6 requests (initial + 5 redirects), got ${hops}`);
        assert.equal(canceledStreams, 6, 'all redirect response streams must be canceled');
      } finally {
        updater.dispose();
      }
    }

    // 3. Legitimate HTTPS redirects succeed AND malicious mirror 302 falls back to direct GitHub candidate
    {
      const fetchedUrls = [];
      const seenRedirectModes = [];
      let mirrorCanceled = false;
      let githubRedirectCanceled = false;

      const mockFetch = async (url, init = {}) => {
        const u = String(url);
        fetchedUrls.push(u);
        seenRedirectModes.push(init.redirect);

        // Release API: gh-proxy redirects maliciously to 169.254.169.254 -> blocked -> falls back to direct api.github.com
        if (u === 'https://gh-proxy.com/https://api.github.com/repos/moduqishi/grassbag/releases/latest') {
          return makeRedirectResponse('http://169.254.169.254/latest/meta-data/', () => {
            mirrorCanceled = true;
          });
        }
        if (u === 'https://api.github.com/repos/moduqishi/grassbag/releases/latest') {
          return new Response(JSON.stringify(releasePayload), {
            status: 200,
            headers: { 'content-type': 'application/json' },
          });
        }

        // SHA256SUMS.txt: direct GitHub 302 -> release-assets.githubusercontent.com
        if (u === 'https://github.com/moduqishi/grassbag/releases/download/v1.9.1/SHA256SUMS.txt') {
          return makeRedirectResponse('https://release-assets.githubusercontent.com/github-production-release-asset/100/SHA256SUMS.txt');
        }
        if (u === 'https://release-assets.githubusercontent.com/github-production-release-asset/100/SHA256SUMS.txt') {
          return new Response(`${validSha}  dsh-gbridge.tgz\n`, { status: 200 });
        }

        // Tarball: gh-proxy maliciously 302 -> 127.0.0.1 -> blocked -> falls back to direct github.com -> 302 -> objects.githubusercontent.com
        if (u === 'https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz') {
          return makeRedirectResponse('https://127.0.0.1/dsh-gbridge.tgz');
        }
        if (u === 'https://github.com/moduqishi/grassbag/releases/download/v1.9.1/dsh-gbridge.tgz') {
          return makeRedirectResponse(
            'https://objects.githubusercontent.com/github-production-release-asset-2e65be/200/dsh-gbridge.tgz?sig=ok',
            () => { githubRedirectCanceled = true; },
          );
        }
        if (u === 'https://objects.githubusercontent.com/github-production-release-asset-2e65be/200/dsh-gbridge.tgz?sig=ok') {
          return new Response(validTgz, { status: 200 });
        }

        throw new Error(`unexpected URL fetched: ${u}`);
      };

      const { ctx, hub } = createDesktopFixtures();
      const updater = createPluginAutoUpdater({
        ctx,
        hub,
        bridgeVersion: '0.2.11',
        dshHome,
        fetchImpl: mockFetch,
        enableTimers: false,
      });
      try {
        const checkRes = await updater.checkForUpdates();
        assert.equal(checkRes.phase, 'idle');
        assert.equal(checkRes.bridgeUpdate.updateAvailable, true);
        assert.equal(mirrorCanceled, true, 'blocked mirror redirect body must be canceled');

        const applyRes = await updater.applyUpdates({ target: 'bridge' });
        assert.equal(applyRes.ok, true);
        assert.equal(applyRes.bridge.ok, true);
        assert.equal(githubRedirectCanceled, true, 'followed GitHub redirect body must be canceled');
        assert.ok(seenRedirectModes.every((m) => m === 'manual'), 'every fetch must set redirect: manual');
        assert.equal(
          fetchedUrls.some((u) => u.includes('169.254.169.254') || u.includes('127.0.0.1')),
          false,
          'must never fetch blocked SSRF redirect targets',
        );
      } finally {
        updater.dispose();
      }
    }
  } finally {
    rmSync(dshHome, { recursive: true, force: true });
  }
});
