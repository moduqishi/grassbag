import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { gzipSync, zstdCompressSync } from 'node:zlib';

import {
  filterSurvivingSqliteAttachmentDigestsSync,
  purgeSqlitePersistenceSync,
  scrubFlatStorageJsonFilesSync,
} from '../lib/ephemeral-sqlite-purge.js';
import { EphemeralSessionManager } from '../lib/ephemeral-sessions.js';
import { createPluginAutoUpdater } from '../lib/plugin-auto-update.js';
import { searchWorkspaceContent } from '../lib/workspace-search.js';

const require = createRequire(import.meta.url);
const { DatabaseSync } = require('node:sqlite');
const INDEX_MODULE_URL = pathToFileURL(fileURLToPath(new URL('../lib/index.js', import.meta.url))).href;

function createMinimalSegmentStoreDb(sqlitePath) {
  const db = new DatabaseSync(sqlitePath);
  db.exec(`
    PRAGMA application_id = 1146310723;
    PRAGMA user_version = 3;
    CREATE TABLE segments (
      segment_id INTEGER PRIMARY KEY,
      segment_uuid TEXT NOT NULL UNIQUE,
      parent_id INTEGER REFERENCES segments(segment_id),
      base_seq INTEGER NOT NULL
    ) STRICT;
    CREATE TABLE segment_paths (
      segment_id INTEGER NOT NULL REFERENCES segments(segment_id),
      member_id INTEGER NOT NULL REFERENCES segments(segment_id),
      end_seq INTEGER NOT NULL,
      PRIMARY KEY (segment_id, member_id)
    ) STRICT, WITHOUT ROWID;
    CREATE TABLE sessions (
      session_key INTEGER PRIMARY KEY,
      session_id TEXT NOT NULL UNIQUE,
      header TEXT NOT NULL,
      head_segment_id INTEGER NOT NULL UNIQUE REFERENCES segments(segment_id),
      inherited_count INTEGER NOT NULL,
      parent_session TEXT GENERATED ALWAYS AS (CASE WHEN json_valid(header) THEN header ->> '$.parentSession' END) VIRTUAL,
      cwd TEXT GENERATED ALWAYS AS (CASE WHEN json_valid(header) THEN header ->> '$.cwd' END) VIRTUAL
    ) STRICT;
    CREATE TABLE cold_segments (
      segment_id INTEGER PRIMARY KEY REFERENCES segments(segment_id),
      archive TEXT NOT NULL UNIQUE,
      sha256 TEXT NOT NULL,
      bytes INTEGER NOT NULL
    ) STRICT;
    CREATE TABLE events (
      event_no INTEGER PRIMARY KEY,
      segment_id INTEGER NOT NULL REFERENCES segments(segment_id),
      seq INTEGER NOT NULL,
      type TEXT NOT NULL,
      time INTEGER NOT NULL,
      codec INTEGER NOT NULL,
      data ANY NOT NULL,
      UNIQUE(segment_id, seq)
    ) STRICT;
  `);
  return db;
}

test('R53-A4 ephemeral-sqlite-purge: blocks cold_segments.archive path traversal reads/deletes, symlinks, and zstd bombs', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-r53-sqlite-purge-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const dshHome = join(root, 'dsh-home');
  const segmentsDir = join(dshHome, 'sessions', '.segments');
  mkdirSync(segmentsDir, { recursive: true });
  const sqlitePath = join(segmentsDir, 'sessions.sqlite');
  const coldDir = `${sqlitePath}.cold`;
  mkdirSync(coldDir, { recursive: true });

  const goodDigest = 'a'.repeat(64);
  const victimDigest = 'b'.repeat(64);
  const symOutsideDigest = 'c'.repeat(64);
  const survivingValidDigest = 'd'.repeat(64);
  const survivingTraversalDigest = 'e'.repeat(64);

  // Victim archive placed outside `.cold` via `../../victim`
  const victimFile = join(dshHome, 'victim.jsonl.zst');
  writeFileSync(
    victimFile,
    zstdCompressSync(Buffer.from(JSON.stringify({ attachmentId: `sha256:${victimDigest}` }) + '\n')),
  );

  // Outside archive referenced via symlink inside `.cold`
  const symOutsideFile = join(root, 'outside-cold.jsonl.zst');
  writeFileSync(
    symOutsideFile,
    zstdCompressSync(Buffer.from(JSON.stringify({ attachmentId: `sha256:${symOutsideDigest}` }) + '\n')),
  );
  symlinkSync(symOutsideFile, join(coldDir, 'seg-sym.jsonl.zst'));

  // Legitimate cold archive for target ephemeral session
  const goodArchiveFile = join(coldDir, 'seg-good-001.jsonl.zst');
  writeFileSync(
    goodArchiveFile,
    zstdCompressSync(Buffer.from(JSON.stringify({ attachmentId: `sha256:${goodDigest}` }) + '\n')),
  );

  // Zstd decompression bomb (36 MiB zeros -> tiny compressed file, exceeds 32 MiB output cap)
  const bombArchiveFile = join(coldDir, 'seg-bomb-001.jsonl.zst');
  writeFileSync(bombArchiveFile, zstdCompressSync(Buffer.alloc(36 * 1024 * 1024)));

  // Surviving session valid cold archive + traversal target
  const keepArchiveFile = join(coldDir, 'seg-keep-001.jsonl.zst');
  writeFileSync(
    keepArchiveFile,
    zstdCompressSync(Buffer.from(JSON.stringify({ attachmentId: `sha256:${survivingValidDigest}` }) + '\n')),
  );
  const keepVictimFile = join(dshHome, 'keep-victim.jsonl.zst');
  writeFileSync(
    keepVictimFile,
    zstdCompressSync(Buffer.from(JSON.stringify({ attachmentId: `sha256:${survivingTraversalDigest}` }) + '\n')),
  );

  const db = createMinimalSegmentStoreDb(sqlitePath);
  try {
    const insSeg = db.prepare('INSERT INTO segments (segment_id, segment_uuid, parent_id, base_seq) VALUES (?, ?, ?, ?)');
    const insPath = db.prepare('INSERT INTO segment_paths (segment_id, member_id, end_seq) VALUES (?, ?, ?)');
    const insSess = db.prepare('INSERT INTO sessions (session_id, header, head_segment_id, inherited_count) VALUES (?, ?, ?, ?)');
    const insEv = db.prepare('INSERT INTO events (segment_id, seq, type, time, codec, data) VALUES (?, ?, ?, ?, ?, ?)');
    const insCold = db.prepare('INSERT INTO cold_segments (segment_id, archive, sha256, bytes) VALUES (?, ?, ?, ?)');

    // Ephemeral session segments: good, traversal, symlink, bomb
    const ephemSegments = [
      [1, 'u-good', 'seg-good-001'],
      [2, 'u-trav', '../../victim'],
      [3, 'u-sym', 'seg-sym'],
      [4, 'u-bomb', 'seg-bomb-001'],
    ];
    for (const [id, uuid, archive] of ephemSegments) {
      insSeg.run(id, uuid, null, 0);
      insPath.run(1, id, 1);
      insEv.run(id, 0, 'cold', Date.now(), 254, Buffer.alloc(0));
      insCold.run(id, archive, '0'.repeat(64), 10);
    }
    insSess.run('ephem-target-1', JSON.stringify({ id: 'ephem-target-1' }), 1, 0);

    // Surviving sessions: valid cold archive + traversal cold archive
    insSeg.run(10, 'u-keep-good', null, 0);
    insPath.run(10, 10, 1);
    insEv.run(10, 0, 'cold', Date.now(), 254, Buffer.alloc(0));
    insCold.run(10, 'seg-keep-001', '0'.repeat(64), 10);
    insSess.run('surviving-good', JSON.stringify({ id: 'surviving-good' }), 10, 0);

    insSeg.run(11, 'u-keep-trav', null, 0);
    insPath.run(11, 11, 1);
    insEv.run(11, 0, 'cold', Date.now(), 254, Buffer.alloc(0));
    insCold.run(11, '../../keep-victim', '0'.repeat(64), 10);
    insSess.run('surviving-trav', JSON.stringify({ id: 'surviving-trav' }), 11, 0);
  } finally {
    db.close();
  }

  const purgeRes = purgeSqlitePersistenceSync({
    dshHome,
    targetSids: new Set(['ephem-target-1']),
  });

  assert.equal(purgeRes.deletedSessions, 1);
  assert.equal(purgeRes.harvestedDigests.has(goodDigest), true, 'valid cold archive digest should be harvested');
  assert.equal(purgeRes.harvestedDigests.has(victimDigest), false, 'path traversal archive must NOT be read');
  assert.equal(purgeRes.harvestedDigests.has(symOutsideDigest), false, 'symlink cold archive must NOT be followed');
  assert.equal(existsSync(goodArchiveFile), false, 'valid evicted archive should be removed');
  assert.equal(existsSync(victimFile), true, 'outside traversal target must NOT be deleted');
  assert.equal(existsSync(symOutsideFile), true, 'symlink target outside .cold must remain intact');

  // Surviving scan must read valid cold archive but ignore traversal archive
  const remaining = new Set([survivingValidDigest, survivingTraversalDigest]);
  filterSurvivingSqliteAttachmentDigestsSync({
    dshHome,
    remaining,
    excludedSids: new Set(['ephem-target-1']),
  });
  assert.equal(remaining.has(survivingValidDigest), false, 'valid surviving cold archive should protect its digest');
  assert.equal(remaining.has(survivingTraversalDigest), true, 'traversal surviving cold archive must NOT be read');

  // scrubFlatStorageJsonFilesSync: refuse symlink JSON, atomically rewrite regular JSON with 0o600
  const storagesDir = join(dshHome, 'storages');
  mkdirSync(storagesDir, { recursive: true });
  const outsideJson = join(root, 'outside-projcache.json');
  const outsideOrig = JSON.stringify({ 'ephem-target-1': { sessionId: 'ephem-target-1' } });
  writeFileSync(outsideJson, outsideOrig, 'utf8');
  symlinkSync(outsideJson, join(storagesDir, 'session_projcache.json'));

  const regularFeedback = join(storagesDir, 'message_feedback.json');
  writeFileSync(
    regularFeedback,
    JSON.stringify({ 'ephem-target-1': { ok: true }, 'keep-sid': { ok: true } }),
    'utf8',
  );

  scrubFlatStorageJsonFilesSync({
    dshHome,
    targetSids: new Set(['ephem-target-1']),
  });

  assert.equal(readFileSync(outsideJson, 'utf8'), outsideOrig, 'symlinked flat storage JSON must not be read or overwritten');
  const scrubbed = JSON.parse(readFileSync(regularFeedback, 'utf8'));
  assert.deepEqual(scrubbed, { 'keep-sid': { ok: true } });
  assert.equal(lstatSync(regularFeedback).mode & 0o777, 0o600);
});

test('R53-A4 ephemeral-sessions: rejects symlink/oversized reads and refuses symlink targets in _writeRegistryMarkerAsync & _decodeTranscriptFileText', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-r53-ephem-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const dshHome = join(root, 'dsh-home');
  const scratchRoot = join(root, 'scratch');
  mkdirSync(dshHome, { recursive: true });
  mkdirSync(scratchRoot, { recursive: true });

  // 1. Symlinked deleted-state file must be ignored on load
  const outsideDeleted = join(root, 'outside-deleted.json');
  writeFileSync(outsideDeleted, JSON.stringify({ v: 1, deletedIds: ['poisoned-sid-1'], deferredUnarchiveIds: ['poisoned-sid-2'] }), 'utf8');
  symlinkSync(outsideDeleted, join(dshHome, '.gbridge-deleted-persistent-sessions.json'));

  const mgr = new EphemeralSessionManager({
    dshHome,
    ephemeralRootDir: scratchRoot,
    logger: { info() {}, warn() {}, debug() {} },
  });
  t.after(() => mgr.dispose?.({ preserveActive: false }));

  assert.equal(mgr.deletedPersistentSessionIds.has('poisoned-sid-1'), false, 'symlinked deleted state file must not be read');
  assert.equal(mgr.pendingDeferredUnarchiveIds.has('poisoned-sid-2'), false);

  // 2. Oversized deleted-state file (> 512 KiB) must be ignored
  unlinkSync(join(dshHome, '.gbridge-deleted-persistent-sessions.json'));
  const bigPad = 'x'.repeat(600 * 1024);
  writeFileSync(
    join(dshHome, '.gbridge-deleted-persistent-sessions.json'),
    JSON.stringify({ v: 1, deletedIds: ['oversized-sid-1'], pad: bigPad }),
    'utf8',
  );
  const mgr2 = new EphemeralSessionManager({
    dshHome,
    ephemeralRootDir: scratchRoot,
    logger: { info() {}, warn() {}, debug() {} },
  });
  t.after(() => mgr2.dispose?.({ preserveActive: false }));
  assert.equal(mgr2.deletedPersistentSessionIds.has('oversized-sid-1'), false, 'oversized deleted state file must be rejected');

  // 3. _decodeTranscriptFileText reads regular file and refuses symlink
  const regularTranscript = join(root, 'regular.jsonl');
  writeFileSync(regularTranscript, '{"msg":"hello-regular"}\n', 'utf8');
  const outsideSecret = join(root, 'outside-secret.jsonl');
  writeFileSync(outsideSecret, '{"msg":"SECRET_OUTSIDE_TRANSCRIPT"}\n', 'utf8');
  const symTranscript = join(root, 'sym.jsonl');
  symlinkSync(outsideSecret, symTranscript);

  assert.equal(await mgr._decodeTranscriptFileText(regularTranscript), '{"msg":"hello-regular"}\n');
  assert.equal(await mgr._decodeTranscriptFileText(symTranscript), '', '_decodeTranscriptFileText must refuse symlinks');

  // 4. _writeRegistryMarkerAsync refuses to overwrite symlink target and leaves no tmp files
  const alloc = mgr.allocateScratchDir();
  const meta = mgr.registerSession('ephem-live-1', alloc);
  const targetMarker = mgr._registryFilePath(meta.token, mgr.registryDir);
  if (existsSync(targetMarker)) unlinkSync(targetMarker);

  const outsideSentinel = join(root, 'outside-marker-target.json');
  writeFileSync(outsideSentinel, 'DO_NOT_OVERWRITE', 'utf8');
  symlinkSync(outsideSentinel, targetMarker);

  await mgr._writeRegistryMarkerAsync(meta);

  assert.equal(readFileSync(outsideSentinel, 'utf8'), 'DO_NOT_OVERWRITE', '_writeRegistryMarkerAsync must refuse symlink target');
  assert.equal(lstatSync(targetMarker).isSymbolicLink(), true);
  const leftovers = readdirSync(mgr.registryDir).filter((f) => f.endsWith('.tmp'));
  assert.deepEqual(leftovers, [], 'no leftover temp files should remain after symlink rejection');
});

test('R53-A4 plugin-auto-update: refuses symlink state file, symlink cache dir, and symlink cached tarball', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-r53-autoupdate-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const dshHome = join(root, 'dsh-home');
  mkdirSync(dshHome, { recursive: true });

  // 1. Symlinked state file must be ignored (defaults preserved)
  const outsideState = join(root, 'outside-state.json');
  writeFileSync(
    outsideState,
    JSON.stringify({ v: 1, autoUpdateBridge: false, autoUpdatePlugins: false, lastError: 'poisoned-via-symlink' }),
    'utf8',
  );
  symlinkSync(outsideState, join(dshHome, 'gbridge-auto-update.json'));

  const fakeTgz = gzipSync(Buffer.from('fake-tarball-payload-for-r53-a4'));
  const tgzSha = createHash('sha256').update(fakeTgz).digest('hex');

  const releasePayload = {
    tag_name: 'v2.9.9',
    body: `<!-- grassbag-pc-gbridge-v1 version=0.2.99 sha256=${tgzSha} -->`,
    assets: [
      {
        name: 'dsh-gbridge.tgz',
        browser_download_url: 'https://github.com/moduqishi/grassbag/releases/download/v2.9.9/dsh-gbridge.tgz',
      },
      {
        name: 'SHA256SUMS.txt',
        browser_download_url: 'https://github.com/moduqishi/grassbag/releases/download/v2.9.9/SHA256SUMS.txt',
      },
    ],
  };

  let tarballFetches = 0;
  const mockFetch = async (url) => {
    const u = String(url);
    if (u.includes('/releases/latest')) {
      return new Response(JSON.stringify(releasePayload), { status: 200, headers: { 'content-type': 'application/json' } });
    }
    if (u.includes('SHA256SUMS.txt')) {
      return new Response(`${tgzSha}  dsh-gbridge.tgz\n`, { status: 200 });
    }
    if (u.includes('dsh-gbridge.tgz')) {
      tarballFetches += 1;
      return new Response(fakeTgz, { status: 200 });
    }
    return new Response('not found', { status: 404 });
  };

  const makeCtx = () => ({
    get(key) {
      if (key === 'profileContext') return { name: 'desktop' };
      if (key === 'pluginManager') {
        return {
          listBundles: async () => [{ name: 'dsh-gbridge', version: '0.2.11', installed: true, enabled: true, availability: 'profile', removable: true, update: 'tarball' }],
          removeBundle: async () => ({ application: 'applied' }),
          installBundle: async () => ({ application: 'applied' }),
        };
      }
      if (key === 'hmr') return { active: true };
      return undefined;
    },
  });
  const hub = { activeTurns: new Map(), pendingTurnEndTimers: new Map(), pendingInteractions: new Map(), publish() {} };

  const updater = createPluginAutoUpdater({
    ctx: makeCtx(),
    hub,
    logger: { info() {}, warn() {}, debug() {} },
    bridgeVersion: '0.2.11',
    dshHome,
    fetchImpl: mockFetch,
    dnsLookupImpl: async () => [{ address: '140.82.112.4', family: 4 }],
  });
  t.after(() => updater.dispose());

  const initial = updater.getSummarySnapshot();
  assert.equal(initial.autoUpdateBridge, true, 'symlinked state file must not override default autoUpdateBridge');
  assert.equal(initial.lastError, null, 'symlinked state file must not inject lastError');

  // 2. Symlinked cacheDir must be rejected by ensureSafeDirSync
  const outsideCacheDir = join(root, 'outside-cache-dir');
  mkdirSync(outsideCacheDir, { recursive: true });
  mkdirSync(join(dshHome, 'cache'), { recursive: true });
  const cacheDirPath = join(dshHome, 'cache', 'gbridge-updates');
  symlinkSync(outsideCacheDir, cacheDirPath);

  await assert.rejects(
    () => updater.applyUpdates({ target: 'bridge', force: true }),
    /symlink or non-directory/i,
    'symlinked cache dir must be refused by ensureSafeDirSync',
  );
  assert.deepEqual(readdirSync(outsideCacheDir), [], 'nothing should be written to symlinked cache dir');

  // 3. Real cacheDir containing a symlinked cached tarball must NOT hit cache AND must NOT overwrite symlink target
  unlinkSync(cacheDirPath);
  mkdirSync(cacheDirPath, { recursive: true, mode: 0o700 });
  const outsideTarball = join(root, 'outside-real.tgz');
  writeFileSync(outsideTarball, fakeTgz);
  const cachedTarballLink = join(cacheDirPath, `dsh-gbridge-${tgzSha.slice(0, 12)}.tgz`);
  symlinkSync(outsideTarball, cachedTarballLink);

  tarballFetches = 0;
  await assert.rejects(
    () => updater.applyUpdates({ target: 'bridge', force: true }),
    (err) => err?.code === 'ELOOP' || /unsafe target/i.test(String(err?.message || '')),
    'symlinked cached tarball must not be trusted as cache hit and must be refused on atomic write',
  );
  assert.equal(tarballFetches, 1, 'should not accept symlinked cached tarball as cache hit');
  assert.equal(readFileSync(outsideTarball).equals(fakeTgz), true, 'outside symlink target must remain unmodified');
});

test('R53-A4 index.js: secrets/runtime/LAN-token/PID reads and attSweepMarker write refuse symlinks', () => {
  const root = mkdtempSync(join(tmpdir(), 'gb-r53-index-'));
  try {
    const dshHome = join(root, 'dsh-home');
    mkdirSync(join(dshHome, 'attachments', 'v1'), { recursive: true });

    // Outside sensitive files that symlinks point to
    const outsideSecrets = join(root, 'outside-secrets.json');
    writeFileSync(outsideSecrets, JSON.stringify({ token: 'STOLEN_BRIDGE_TOKEN', phoneToken: 'STOLEN_PHONE_TOKEN' }), 'utf8');
    const secretsLink = join(root, 'secrets-link.json');
    symlinkSync(outsideSecrets, secretsLink);

    const outsideLanToken = join(root, 'outside-lan-token.txt');
    writeFileSync(outsideLanToken, 'EXTERNAL_POISONED_LAN_TOKEN_123456\n', 'utf8');
    symlinkSync(outsideLanToken, join(dshHome, 'gbridge-lan-token'));

    const outsideRuntime = join(root, 'outside-runtime.json');
    const runtimeLink = join(dshHome, 'gbridge-runtime.json');
    symlinkSync(outsideRuntime, runtimeLink);

    const outsidePid = join(root, 'outside-pid.txt');
    const pidLink = join(root, 'bridge-pid-link');
    symlinkSync(outsidePid, pidLink);

    // Dangling symlink at attSweepMarker targeting a non-existent outside file
    const outsideSweepTarget = join(root, 'should-not-be-created.txt');
    const attSweepMarker = join(dshHome, 'attachments', 'v1', '.symlinks-repaired-v1');
    symlinkSync(outsideSweepTarget, attSweepMarker);

    // Run child node process importing index.js and exercising secrets latch, LAN token/runtime, PID exit hook, and attSweepMarker
    const script = `
      import { writeFileSync } from 'node:fs';
      // Populate outside runtime & pid files with current child PID to verify exit/cleanup refuses symlink read/unlink
      writeFileSync(${JSON.stringify(outsideRuntime)}, JSON.stringify({ v: 1, pid: process.pid, port: 12345 }), 'utf8');
      writeFileSync(${JSON.stringify(outsidePid)}, String(process.pid) + '\\n', 'utf8');

      // Capture the 4000ms attSweepMarker timer callback so we can run it immediately
      const origSetTimeout = globalThis.setTimeout;
      const capturedSweepFns = [];
      globalThis.setTimeout = (fn, ms, ...args) => {
        if (ms === 4000) {
          capturedSweepFns.push(() => fn(...args));
          return { unref() {} };
        }
        return origSetTimeout(fn, ms, ...args);
      };

      const mod = await import(${JSON.stringify(INDEX_MODULE_URL)});
      const latched = globalThis[Symbol.for('grassbag.gbridge.secrets')];

      // Exercise apply() -> triggers attachments inject (attSweepMarker) + PID cleanup registration + pairing/LAN token check
      const effects = [];
      let attCb = null;
      const ctx = {
        logger: { info() {}, warn() {}, debug() {} },
        provide() {},
        effect(fn) { const d = fn(); if (typeof d === 'function') effects.push(d); },
        inject(deps, cb) {
          if (Array.isArray(deps) && deps.includes('attachments')) attCb = cb;
        },
        get() { return undefined; },
      };
      mod.apply(ctx, { lanEnabled: true, lanPort: 0 });
      if (attCb) {
        attCb({ effect() {}, get() { return undefined; } });
      }
      for (const fn of capturedSweepFns) fn();
      await new Promise((r) => origSetTimeout(r, 80));

      // Dispose core (exercises cleanupLanRuntimeDescriptor on symlinked gbridge-runtime.json)
      for (const d of effects) { try { d(); } catch {} }

      process.stdout.write(JSON.stringify({
        latchedToken: latched?.token ?? null,
        latchedPhoneToken: latched?.phoneToken ?? null,
        capturedSweepCount: capturedSweepFns.length,
      }));
    `;

    const stdout = execFileSync(process.execPath, ['--input-type=module', '-e', script], {
      env: {
        ...process.env,
        DSH_HOME: dshHome,
        GBRIDGE_SECRETS_FILE: secretsLink,
        GBRIDGE_PID_FILE: pidLink,
        GBRIDGE_TOKEN: '',
        GBRIDGE_PHONE_TOKEN: '',
      },
      encoding: 'utf8',
    });

    const out = JSON.parse(stdout);
    assert.equal(out.latchedToken, null, 'symlinked GBRIDGE_SECRETS_FILE must not latch outside token');
    assert.equal(out.latchedPhoneToken, null, 'symlinked GBRIDGE_SECRETS_FILE must not latch outside phoneToken');
    assert.equal(out.capturedSweepCount, 1, 'attSweepMarker repair task should have executed');

    // Verify all outside files are intact and dangling symlink target was NOT created
    assert.equal(existsSync(outsideSecrets), true, 'outside secrets target must remain intact');
    assert.equal(readFileSync(outsideLanToken, 'utf8'), 'EXTERNAL_POISONED_LAN_TOKEN_123456\n', 'outside LAN token target must not be overwritten');
    assert.equal(existsSync(outsideRuntime), true, 'outside runtime target must not be unlinked');
    assert.equal(existsSync(outsidePid), true, 'outside PID target must not be unlinked');
    assert.equal(existsSync(outsideSweepTarget), false, 'dangling attSweepMarker symlink must not create outside target file');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('R53-A4 workspace-search: Node fallback opens with O_NOFOLLOW/bounded read and skips external symlinks & oversized files', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'gb-r53-ws-search-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const wsDir = join(root, 'ws');
  const outsideDir = join(root, 'outside');
  mkdirSync(wsDir, { recursive: true });
  mkdirSync(outsideDir, { recursive: true });

  writeFileSync(join(outsideDir, 'secret.txt'), 'R53_SECRET_TOKEN_LEAK\n', 'utf8');
  writeFileSync(join(wsDir, 'safe.txt'), 'R53_SECRET_TOKEN_SAFE\n', 'utf8');
  writeFileSync(join(wsDir, 'oversized.txt'), 'R53_SECRET_TOKEN_BIG\n' + 'x'.repeat(4096), 'utf8');
  symlinkSync(join(outsideDir, 'secret.txt'), join(wsDir, 'leak-link.txt'));

  const res = await searchWorkspaceContent(wsDir, {
    q: 'R53_SECRET_TOKEN',
    engine: 'node',
    maxFileBytes: 1024,
  });

  assert.equal(res.ok, true);
  assert.equal(res.engine, 'node');
  assert.equal(res.matches.length, 1);
  assert.equal(res.matches[0].path, 'safe.txt');
  assert.equal(res.matches[0].text, 'R53_SECRET_TOKEN_SAFE');

  // Directly targeting the symlink via `path` must also fail closed and never leak content
  await assert.rejects(
    () => searchWorkspaceContent(wsDir, { q: 'R53_SECRET_TOKEN', path: 'leak-link.txt', engine: 'node' }),
    (err) => err?.status === 400 || err?.status === 403 || /symlink|outside|workspace/i.test(String(err?.message || '')),
  );
});
