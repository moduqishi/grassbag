import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..', '..', '..');

const supervisorSrc = fs.readFileSync(path.join(__dirname, 'ios-node-supervisor.mjs'), 'utf8');
const workerSrc = fs.readFileSync(path.join(__dirname, 'ios-engine-worker.mjs'), 'utf8');
const shimSrc = fs.readFileSync(path.join(__dirname, 'ios-shim.mjs'), 'utf8');
const iosCtrlSrc = fs.readFileSync(
  path.join(repoRoot, 'app/ios/LocalPackages/GrassBagIosContainer/Sources/IosRuntimeController.swift'),
  'utf8',
);
const androidCtrlSrc = fs.readFileSync(
  path.join(repoRoot, 'app/android/app/src/main/kotlin/dev/grassbag/grassbag/RuntimeController.kt'),
  'utf8',
);

test('iOS Node shims preserve Intl.Segmenter top-level polyfill and lazy-load non-boot modules', () => {
  for (const [name, src] of [
    ['ios-node-supervisor.mjs', supervisorSrc],
    ['ios-engine-worker.mjs', workerSrc],
    ['ios-shim.mjs', shimSrc],
  ]) {
    const firstImportMatch = src.match(/^\s*import\s+[^\n]+/m);
    assert.ok(firstImportMatch, `${name} must have top-level imports`);
    assert.equal(
      firstImportMatch[0].trim(),
      "import './ios-intl-segmenter-shim.mjs';",
      `${name} must keep Intl.Segmenter polyfill as its very first top-level import`,
    );
  }

  // ios-node-supervisor must lazy-load ios-dsh-slot-installer.mjs instead of eager top-level import
  assert.doesNotMatch(
    supervisorSrc,
    /^\s*import\s+\{[^}]*installDshIntoSlot[^}]*\}\s+from\s+['"]\.\/ios-dsh-slot-installer\.mjs['"]/m,
    'ios-node-supervisor.mjs must not eagerly import ios-dsh-slot-installer.mjs at top level',
  );
  assert.match(
    supervisorSrc,
    /import\(['"]\.\/ios-dsh-slot-installer\.mjs['"]\)/,
    'ios-node-supervisor.mjs must lazy-load ios-dsh-slot-installer.mjs on demand',
  );
  assert.match(
    supervisorSrc,
    /fs\.promises\.mkdir\(compileCacheDir/,
    'ios-node-supervisor.mjs should create compileCacheDir asynchronously',
  );
  assert.match(
    supervisorSrc,
    /\[boot-timing\] stage=ios_supervisor_listen/,
    'ios-node-supervisor.mjs should log supervisor listen boot timing',
  );

  // ios-shim must lazy-load ios-ish-rpc.mjs so cold boot never parses iSH RPC client eagerly
  assert.doesNotMatch(
    shimSrc,
    /^\s*import\s+\{[^}]*spawnIshCommand[^}]*\}\s+from\s+['"]\.\/ios-ish-rpc\.mjs['"]/m,
    'ios-shim.mjs must not eagerly import ios-ish-rpc.mjs at top level',
  );
  assert.match(
    shimSrc,
    /import\(['"]\.\/ios-ish-rpc\.mjs['"]\)/,
    'ios-shim.mjs must lazy-load ios-ish-rpc.mjs on first iSH spawn',
  );
});

test('ios-engine-worker parallelizes cold-start prep, avoids redundant patch writes, and logs boot-timing', () => {
  assert.match(
    workerSrc,
    /Promise\.all\(\[\s*Promise\.all\(dirsToCreate\.map/,
    'ios-engine-worker.mjs should parallelize directory creation, shim import, and port probing',
  );
  assert.match(
    workerSrc,
    /if \(existingPatchYaml !== nextPatchYaml\)/,
    'ios-engine-worker.mjs should skip redundant patch YAML writes when unchanged',
  );
  assert.match(
    workerSrc,
    /\[boot-timing\] stage=ios_worker_prep/,
    'ios-engine-worker.mjs should log worker prep boot timing',
  );
  assert.match(
    workerSrc,
    /\[boot-timing\] stage=ios_dsh_import/,
    'ios-engine-worker.mjs should log DSH import boot timing',
  );
});

test('IosRuntimeController.swift uses fast-path caches, async homeSizeKb, reusable loopbackSession, event-driven adaptive polling, and preserves boot sentinel', () => {
  // Boot crash-loop sentinel preserved
  assert.match(iosCtrlSrc, /\.engine-boot-sentinel\.json/);
  assert.match(iosCtrlSrc, /writeBootSentinel\(slot: curSlot, phase: "starting"\)/);
  assert.match(iosCtrlSrc, /schedulePostReadyBootSentinelClear\(slot: curSlot, delaySeconds: 10\.0\)/);

  // Non-blocking homeSizeKb + immutable manifest cache + overlay stamp fast-path
  assert.match(iosCtrlSrc, /private func refreshHomeSizeAsyncIfStale\(\)/);
  assert.match(iosCtrlSrc, /private var bundledManifestLoaded: Bool = false/);
  assert.match(iosCtrlSrc, /private var verifiedOverlayStampKey: String\?/);

  // Reusable thread-safe loopback URLSession (eager `let`, never non-thread-safe `lazy var`)
  assert.match(iosCtrlSrc, /private let loopbackSession: URLSession/);
  assert.doesNotMatch(iosCtrlSrc, /lazy var loopbackSession/);

  // Event-driven wakeup + adaptive millisecond backoff (no fixed 0.12s / 0.22s sleeps)
  assert.match(iosCtrlSrc, /case "supervisor_ready":/);
  assert.match(iosCtrlSrc, /supervisorReadyCondition\.broadcast\(\)/);
  assert.match(iosCtrlSrc, /gbridgeReadyCondition\.broadcast\(\)/);
  assert.match(iosCtrlSrc, /private static func adaptiveProbeBackoffSeconds\(attempt: Int\)/);
  assert.doesNotMatch(iosCtrlSrc, /Thread\.sleep\(forTimeInterval: 0\.12\)/);
  assert.doesNotMatch(iosCtrlSrc, /Thread\.sleep\(forTimeInterval: 0\.22\)/);

  // Stage boot-timing instrumentation
  assert.match(iosCtrlSrc, /\[boot-timing\] stage=\\\(stage\)/);
});

test('Android RuntimeController.kt uses extraction fast-path cache, conditional orphan sweep, concurrent daemons, adaptive backoff, and boot-timing', () => {
  assert.match(androidCtrlSrc, /private var verifiedContainerExtracted: Boolean = false/);
  assert.match(androidCtrlSrc, /private val verifiedExtractedSlots: MutableSet<String> = ConcurrentHashMap\.newKeySet\(\)/);
  assert.match(androidCtrlSrc, /private fun adaptiveProbeBackoffMs\(attempt: Int\): Long/);
  assert.match(androidCtrlSrc, /private fun isLocalDshPortOccupied\(timeoutMs: Int = 35\): Boolean/);
  assert.match(androidCtrlSrc, /val daemonsLatch = CountDownLatch\(2\)/);
  assert.match(androidCtrlSrc, /\[boot-timing\] stage=\$stage ms=\$stageMs total_ms=\$totalMs/);
  assert.doesNotMatch(androidCtrlSrc, /Thread\.sleep\(500L\)/);
  assert.doesNotMatch(androidCtrlSrc, /Thread\.sleep\(350L\)/);
});
