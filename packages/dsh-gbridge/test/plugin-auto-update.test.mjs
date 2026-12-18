import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { gzipSync } from 'node:zlib';
import { createPluginAutoUpdater } from '../lib/plugin-auto-update.js';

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
