import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const BUILD_VENDORS_SH = path.join(ROOT_DIR, 'runtime/scripts/build-ios-vendors.sh');
const PODSPEC_PATH = path.join(
  ROOT_DIR,
  'app/ios/LocalPackages/GrassBagIosContainer/GrassBagIosContainer.podspec',
);
const ISH_BRIDGE_M = path.join(
  ROOT_DIR,
  'app/ios/LocalPackages/GrassBagIosContainer/Sources/GbIshBridge.m',
);
const ISH_BRIDGE_H = path.join(
  ROOT_DIR,
  'app/ios/LocalPackages/GrassBagIosContainer/Sources/include/GbIshBridge.h',
);
const NODE_BRIDGE_H = path.join(
  ROOT_DIR,
  'app/ios/LocalPackages/GrassBagIosContainer/Sources/include/GbNodeMobileBridge.h',
);
const CONTROLLER_SWIFT = path.join(
  ROOT_DIR,
  'app/ios/LocalPackages/GrassBagIosContainer/Sources/IosRuntimeController.swift',
);
const EXTRACTOR_SWIFT = path.join(
  ROOT_DIR,
  'app/ios/LocalPackages/GrassBagIosContainer/Sources/IosTarGzExtractor.swift',
);
const HTTP_SERVER_SWIFT = path.join(
  ROOT_DIR,
  'app/ios/LocalPackages/GrassBagIosContainer/Sources/IosLocalHttpServer.swift',
);
const BUILD_BUNDLE_SH = path.join(ROOT_DIR, 'runtime/scripts/build-ios-runtime-bundle.sh');
const SOURCES_DIR = path.join(
  ROOT_DIR,
  'app/ios/LocalPackages/GrassBagIosContainer/Sources',
);
const WORKFLOW_PATH = path.join(ROOT_DIR, '.github/workflows/android-release.yml');

const EXPECTED_DISABLED_MSG = '当前版本为轻量化模式（已默认关闭 iSH），如需终端命令请连接远程主机';

function parseDryRun(args) {
  const out = execFileSync('bash', [BUILD_VENDORS_SH, ...args, '--dry-run'], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  const map = {};
  for (const line of out.trim().split('\n')) {
    const eq = line.indexOf('=');
    if (eq > 0) {
      map[line.slice(0, eq)] = line.slice(eq + 1);
    }
  }
  return map;
}

function getIosSimSdkPath() {
  if (process.platform !== 'darwin') return null;
  try {
    const out = execFileSync('xcrun', ['--sdk', 'iphonesimulator', '--show-sdk-path'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim();
    return out || null;
  } catch {
    return null;
  }
}

test('build-ios-vendors.sh defaults to skipping iSH and supports --skip-ish / --with-ish', () => {
  assert.deepEqual(parseDryRun([]), {
    SKIP_NODE: '0',
    SKIP_ISH: '1',
    GRASSBAG_HAS_ISH: '0',
    BUILD_NODE_SOURCE: '0',
    CLEAN: '0',
  });

  assert.equal(parseDryRun(['--skip-ish']).SKIP_ISH, '1');
  assert.equal(parseDryRun(['--skip-ish']).GRASSBAG_HAS_ISH, '0');

  assert.equal(parseDryRun(['--with-ish']).SKIP_ISH, '0');
  assert.equal(parseDryRun(['--with-ish']).GRASSBAG_HAS_ISH, '1');

  // Last flag wins
  assert.equal(parseDryRun(['--with-ish', '--skip-ish']).SKIP_ISH, '1');
  assert.equal(parseDryRun(['--skip-ish', '--with-ish']).SKIP_ISH, '0');

  // --skip-node + default
  assert.equal(parseDryRun(['--skip-node']).SKIP_NODE, '1');
  assert.equal(parseDryRun(['--skip-node']).SKIP_ISH, '1');

  // Help documents both flags
  const help = execFileSync('bash', [BUILD_VENDORS_SH, '--help'], { encoding: 'utf8' });
  assert.match(help, /--skip-ish/);
  assert.match(help, /--with-ish/);
  assert.match(help, /--dry-run/);

  // Unknown option fails
  const bad = spawnSync('bash', [BUILD_VENDORS_SH, '--unknown-flag'], { encoding: 'utf8' });
  assert.notEqual(bad.status, 0);
  assert.match(bad.stderr, /Unknown option/);
});

test('GrassBagIosContainer.podspec gates GRASSBAG_HAS_ISH on libish.a presence and keeps NodeMobile dlopen-only', () => {
  const podspec = fs.readFileSync(PODSPEC_PATH, 'utf8');
  assert.match(podspec, /if File\.exist\?\(ish_device_lib\) && File\.exist\?\(ish_sim_lib\)/);
  assert.match(podspec, /preprocessor_defs << 'GRASSBAG_HAS_ISH=1'/);
  assert.equal(
    /-weak_framework\s+NodeMobile|-framework\s+NodeMobile/.test(podspec),
    false,
    'Podspec must not eagerly link NodeMobile (preserves PR #237 dlopen-only contract)',
  );
});

test('IosRuntimeController.swift degrades cleanly to nodemobile-only without iSH', () => {
  const src = fs.readFileSync(CONTROLLER_SWIFT, 'utf8');

  assert.ok(src.includes(EXPECTED_DISABLED_MSG), 'Controller must embed the exact Chinese degradation message');
  assert.match(src, /private var isIshAvailable:\s*Bool\s*\{\s*GbIshBridge\.shared\.isAvailable\s*\}/);
  assert.match(src, /private var currentExecutorMode:\s*String\s*\{\s*isIshAvailable \? "ish\+nodemobile" : "nodemobile-only"\s*\}/);
  assert.match(src, /"executorMode":\s*currentExecutorMode/);
  assert.match(src, /"configuredExecutorMode":\s*currentExecutorMode/);
  assert.match(src, /"ishAvailable":\s*isIshAvailable/);
  assert.equal(
    /"executorMode":\s*"ish\+nodemobile"/.test(src),
    false,
    'No hardcoded ish+nodemobile executorMode should remain',
  );

  // Must not require baseRootfs / ios-alpine-arm64.gbag when iSH is unavailable
  assert.match(src, /private func isContainerExtracted\(\)\s*->\s*Bool\s*\{\s*if !isIshAvailable \{\s*return true\s*\}/);
  assert.match(src, /if isIshAvailable && \(forceExtractContainer \|\| !isContainerExtracted\(\)\)/);
  assert.match(src, /let canReplaceRootfs = self\.isIshAvailable && !GbIshBridge\.shared\.isBooted/);

  // Must guard ensureIshBooted and installToolkit
  assert.match(src, /private func ensureIshBooted\(\) throws \{\s*guard isIshAvailable else \{/);
  assert.match(
    src,
    /public func installToolkit\([\s\S]*?guard self\.isIshAvailable else \{\s*completion\(\["ok": false, "error": Self\.ishDisabledMessage\]\)/,
  );

  // Exports env vars to NodeMobile supervisor/worker
  assert.match(src, /Darwin\.setenv\("GRASSBAG_IOS_ISH_AVAILABLE", isIshAvailable \? "1" : "0", 1\)/);
  assert.match(src, /Darwin\.setenv\("GRASSBAG_IOS_EXECUTOR_MODE", currentExecutorMode, 1\)/);

  // pty-stream emits structured error before exit
  assert.match(
    src,
    /case \("POST", "\/v1\/ish\/pty-stream"\):[\s\S]*?writer\.writeNdjson\(\["type": "error", "error": errMsg, "exitCode": 127\]\)/,
  );
});

test('R9-A1: rebuild download estimate passes slotOk: false, engine_ready includes ishAvailable, r1 fallbacks updated to r2, and RPC auth precedes body read', () => {
  const controller = fs.readFileSync(CONTROLLER_SWIFT, 'utf8');
  const extractor = fs.readFileSync(EXTRACTOR_SWIFT, 'utf8');
  const httpServer = fs.readFileSync(HTTP_SERVER_SWIFT, 'utf8');
  const buildBundle = fs.readFileSync(BUILD_BUNDLE_SH, 'utf8');

  // 1. Rebuild download estimate forces slotOk: false so engineInit is included in both modes
  assert.equal(
    /forRebuild\s*\?\s*slotOk\s*:\s*slotOk/.test(controller),
    false,
    'Identity ternary forRebuild ? slotOk : slotOk must be removed',
  );
  assert.match(
    controller,
    /computeDownloadEstimate\(manifest:\s*manifest,\s*slotOk:\s*forRebuild \? false : slotOk\)/,
  );
  assert.match(
    controller,
    /if isIshAvailable \{\s*keys = slotOk \? \["baseRootfs"\] : \["baseRootfs", "engineInit"\]\s*\} else \{\s*keys = slotOk \? \[\] : \["engineInit"\]\s*\}/,
  );

  // 2. Deprecated ios-runtime-arm64-r1 fallbacks updated to ios-runtime-arm64-r2
  assert.equal(controller.includes('ios-runtime-arm64-r1'), false, 'IosRuntimeController.swift must not fall back to r1');
  assert.equal(extractor.includes('ios-runtime-arm64-r1'), false, 'IosTarGzExtractor.swift must not fall back to r1');
  assert.equal(buildBundle.includes('ios-runtime-arm64-r1'), false, 'build-ios-runtime-bundle.sh must not fall back to r1');
  assert.match(controller, /let releaseTag = \(manifest\?\["runtimeTag"\] as\? String\) \?\? "ios-runtime-arm64-r2"/);
  assert.match(controller, /let releaseTag = \(\(manifest\["runtimeTag"\] as\? String\) \?\? "ios-runtime-arm64-r2"\)/);
  assert.match(extractor, /let tag = \(\(manifest\["runtimeTag"\] as\? String\) \?\? "ios-runtime-arm64-r2"\)/);
  assert.match(buildBundle, /RUNTIME_TAG="\$\{RUNTIME_TAG:-ios-runtime-arm64-r2\}"/);

  // 3. engine_ready payload includes ishAvailable alongside executorMode
  assert.match(
    controller,
    /emit\("engine_ready",\s*\[[\s\S]*?"executorMode":\s*currentExecutorMode,[\s\S]*?"ishAvailable":\s*isIshAvailable,[\s\S]*?\]\)/,
  );

  // 4. Local RPC server checks Bearer token (constant-time) before content-length parsing and body read loop
  const authIdx = httpServer.indexOf('Self.constantTimeEqual(auth, expectedAuth)');
  const contentLengthIdx = httpServer.indexOf('headers["content-length"]');
  const bodySubdataIdx = httpServer.indexOf('var body = raw.subdata(in: bodyStart..<initialBodyEnd)');
  const bodyLoopIdx = httpServer.indexOf('while body.count < expectedContentLength');
  assert.ok(authIdx > 0, 'IosLocalHttpServer.swift must perform constantTimeEqual auth check');
  assert.ok(contentLengthIdx > 0, 'IosLocalHttpServer.swift must parse content-length header');
  assert.ok(bodySubdataIdx > 0, 'IosLocalHttpServer.swift must slice initial body bytes');
  assert.ok(bodyLoopIdx > 0, 'IosLocalHttpServer.swift must loop to read remaining body');
  assert.ok(authIdx < contentLengthIdx, 'Bearer auth must execute before content-length parsing');
  assert.ok(authIdx < bodySubdataIdx, 'Bearer auth must execute before body allocation');
  assert.ok(authIdx < bodyLoopIdx, 'Bearer auth must execute before body recv loop');
});

test('GbIshBridge.m stub message matches unified degradation copy', () => {
  const src = fs.readFileSync(ISH_BRIDGE_M, 'utf8');
  assert.ok(src.includes(EXPECTED_DISABLED_MSG));
  assert.match(src, /#if defined\(GRASSBAG_HAS_ISH\) && GRASSBAG_HAS_ISH/);
});

test('android-release.yml invokes --skip-ish, asserts no Vendor/ish, and preserves PR #237 and PR #238', () => {
  const yml = fs.readFileSync(WORKFLOW_PATH, 'utf8');
  assert.match(yml, /bash runtime\/scripts\/build-ios-vendors\.sh --skip-ish/);
  assert.match(yml, /test ! -d "\$\{FLUTTER_WORKDIR\}\/ios\/LocalPackages\/GrassBagIosContainer\/Vendor\/ish"/);
  assert.match(yml, /bash runtime\/scripts\/build-ios-runtime-bundle\.sh --thin/);
  assert.match(yml, /chmod -R a\+rX "\$\{RUNNER_TEMP\}\/ipa-stage\/Payload\/Runner\.app"/);
});

test('macOS/Xcode syntax check for GbIshBridge.m (GRASSBAG_HAS_ISH=0) and IosRuntimeController.swift', (t) => {
  const sdk = getIosSimSdkPath();
  if (!sdk) {
    t.skip('Xcode iphonesimulator SDK not available on this host');
    return;
  }

  // 1. Objective-C syntax check with GRASSBAG_HAS_ISH=0
  execFileSync(
    'xcrun',
    [
      '--sdk',
      'iphonesimulator',
      'clang',
      '-fsyntax-only',
      '-fobjc-arc',
      '-arch',
      'arm64',
      '-mios-simulator-version-min=15.0',
      '-DGRASSBAG_HAS_ISH=0',
      '-Wall',
      '-Wextra',
      `-I${SOURCES_DIR}`,
      ISH_BRIDGE_M,
    ],
    { stdio: 'pipe' },
  );

  // 2. Swift typecheck with both GRASSBAG_HAS_ISH=0 and GRASSBAG_HAS_ISH=1 bridging headers
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-ios-typecheck-'));
  const bridgingHeader = path.join(tmpDir, 'bridging.h');
  try {
    fs.writeFileSync(
      bridgingHeader,
      `#import "${ISH_BRIDGE_H}"\n#import "${NODE_BRIDGE_H}"\n`,
      'utf8',
    );
    const swiftFiles = fs
      .readdirSync(SOURCES_DIR)
      .filter((f) => f.endsWith('.swift'))
      .map((f) => path.join(SOURCES_DIR, f));

    for (const hasIsh of ['0', '1']) {
      execFileSync(
        'xcrun',
        [
          '--sdk',
          'iphonesimulator',
          'swiftc',
          '-typecheck',
          '-target',
          'arm64-apple-ios15.0-simulator',
          '-sdk',
          sdk,
          '-import-objc-header',
          bridgingHeader,
          '-Xcc',
          `-DGRASSBAG_HAS_ISH=${hasIsh}`,
          ...swiftFiles,
        ],
        { stdio: 'pipe' },
      );
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});
