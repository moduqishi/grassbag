import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const ENTITLEMENTS_PATH = path.join(ROOT_DIR, 'app/ios/Runner/Runner.entitlements');
const PBXPROJ_PATH = path.join(ROOT_DIR, 'app/ios/Runner.xcodeproj/project.pbxproj');
const BRIDGE_PATH = path.join(ROOT_DIR, 'app/ios/Runner/GrassBagIosBridge.swift');
const RUNTIME_CONTROLLER_PATH = path.join(
  ROOT_DIR,
  'app/ios/LocalPackages/GrassBagIosContainer/Sources/IosRuntimeController.swift',
);
const RELEASE_WORKFLOW_PATH = path.join(ROOT_DIR, '.github/workflows/android-release.yml');

function hasPlutil() {
  if (process.platform !== 'darwin') return false;
  try {
    execFileSync('plutil', ['-help'], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

test('Runner.entitlements declares increased-memory-limit and extended-virtual-addressing', () => {
  assert.equal(fs.existsSync(ENTITLEMENTS_PATH), true, 'Runner.entitlements must exist');
  const xml = fs.readFileSync(ENTITLEMENTS_PATH, 'utf8');

  assert.match(xml, /^<\?xml version="1\.0" encoding="UTF-8"\?>/);
  assert.match(xml, /<!DOCTYPE plist PUBLIC "-\/\/Apple\/\/DTD PLIST 1\.0\/\/EN"/);
  assert.match(xml, /<plist version="1\.0">\s*<dict>[\s\S]*<\/dict>\s*<\/plist>/);
  assert.match(
    xml,
    /<key>com\.apple\.developer\.kernel\.increased-memory-limit<\/key>\s*<true\/>/,
  );
  assert.match(
    xml,
    /<key>com\.apple\.developer\.kernel\.extended-virtual-addressing<\/key>\s*<true\/>/,
  );

  if (hasPlutil()) {
    execFileSync('plutil', ['-lint', ENTITLEMENTS_PATH], { stdio: 'pipe' });
  }
});

test('Runner.xcodeproj gates Runner.entitlements behind ENABLE_EXTENDED_MEMORY_ENTITLEMENTS across Debug/Release/Profile', () => {
  const pbx = fs.readFileSync(PBXPROJ_PATH, 'utf8');

  // File reference exists and uses entitlements file type
  const refMatch = pbx.match(
    /([0-9A-F]{24}) \/\* Runner\.entitlements \*\/ = \{isa = PBXFileReference; lastKnownFileType = text\.plist\.entitlements; path = Runner\.entitlements; sourceTree = "<group>"; \};/,
  );
  assert.ok(refMatch, 'PBXFileReference for Runner.entitlements must be declared');
  const fileRefId = refMatch[1];

  // Referenced in Runner PBXGroup
  const runnerGroupMatch = pbx.match(
    /97C146F01CF9000F007C117D \/\* Runner \*\/ = \{[\s\S]*?children = \(([\s\S]*?)\);/,
  );
  assert.ok(runnerGroupMatch, 'Runner PBXGroup must exist');
  assert.ok(
    runnerGroupMatch[1].includes(`${fileRefId} /* Runner.entitlements */,`),
    'Runner.entitlements must be listed in Runner PBXGroup children',
  );

  // Must NOT be bundled in PBXBuildFile / PBXResourcesBuildPhase
  const buildFileSection = pbx.match(
    /\/\* Begin PBXBuildFile section \*\/([\s\S]*?)\/\* End PBXBuildFile section \*\//,
  );
  assert.ok(buildFileSection);
  assert.equal(
    buildFileSection[1].includes('Runner.entitlements'),
    false,
    'Runner.entitlements must not be copied as a build file/resource',
  );

  // All 3 Runner target build configs (Debug, Release, Profile) must gate CODE_SIGN_ENTITLEMENTS
  // behind ENABLE_EXTENDED_MEMORY_ENTITLEMENTS (default NO) so free Personal Team / sideload
  // builds do not fail AMFI with restricted kernel memory entitlements.
  const runnerConfigIds = [
    '97C147061CF9000F007C117D', // Debug
    '97C147071CF9000F007C117D', // Release
    '249021D4217E4FDB00AE95B9', // Profile
  ];
  for (const cfgId of runnerConfigIds) {
    const cfgPattern = new RegExp(
      `${cfgId} \\/\\* (?:Debug|Release|Profile) \\*\\/ = \\{[\\s\\S]*?buildSettings = \\{([\\s\\S]*?)\\};`,
    );
    const cfgMatch = pbx.match(cfgPattern);
    assert.ok(cfgMatch, `Runner target build configuration ${cfgId} must exist`);
    assert.match(
      cfgMatch[1],
      /ENABLE_EXTENDED_MEMORY_ENTITLEMENTS = NO;/,
      `Runner target config ${cfgId} must default ENABLE_EXTENDED_MEMORY_ENTITLEMENTS to NO`,
    );
    assert.match(
      cfgMatch[1],
      /CODE_SIGN_ENTITLEMENTS_1 = Runner\/Runner\.entitlements;/,
      `Runner target config ${cfgId} must enable Runner.entitlements when ENABLE_EXTENDED_MEMORY_ENTITLEMENTS=1`,
    );
    assert.match(
      cfgMatch[1],
      /CODE_SIGN_ENTITLEMENTS_YES = Runner\/Runner\.entitlements;/,
      `Runner target config ${cfgId} must enable Runner.entitlements when ENABLE_EXTENDED_MEMORY_ENTITLEMENTS=YES`,
    );
    assert.match(
      cfgMatch[1],
      /CODE_SIGN_ENTITLEMENTS = "\$\(CODE_SIGN_ENTITLEMENTS_\$\(ENABLE_EXTENDED_MEMORY_ENTITLEMENTS\)\)";/,
      `Runner target config ${cfgId} must expand CODE_SIGN_ENTITLEMENTS via ENABLE_EXTENDED_MEMORY_ENTITLEMENTS`,
    );
  }

  // Exactly 3 CODE_SIGN_ENTITLEMENTS entries (Runner Debug/Release/Profile only, not RunnerTests)
  const allEntitlementEntries = pbx.match(/CODE_SIGN_ENTITLEMENTS\s*=/g) ?? [];
  assert.equal(allEntitlementEntries.length, 3);

  if (hasPlutil()) {
    execFileSync('plutil', ['-lint', PBXPROJ_PATH], { stdio: 'pipe' });
  }
});

test('GrassBagIosBridge closes memory-warning loop to Flutter and IosRuntimeController', () => {
  const bridge = fs.readFileSync(BRIDGE_PATH, 'utf8');
  const controller = fs.readFileSync(RUNTIME_CONTROLLER_PATH, 'utf8');

  assert.match(
    bridge,
    /forName:\s*UIApplication\.didReceiveMemoryWarningNotification[\s\S]*?handleSystemMemoryWarning\(\)/,
  );

  const memHandlerMatch = bridge.match(
    /private func handleSystemMemoryWarning\(\)\s*\{([\s\S]*?)\n  \}/,
  );
  assert.ok(memHandlerMatch, 'handleSystemMemoryWarning() helper must exist');
  const body = memHandlerMatch[1];

  assert.match(body, /evictAllPdfDocs\(\)/);
  assert.match(body, /emitEvent\("device\.memory_pressure",\s*data:\s*\[/);
  assert.match(body, /"severe":\s*true/);
  assert.match(body, /"level":\s*"critical"/);
  assert.match(body, /"platform":\s*"ios"/);
  assert.match(body, /IosRuntimeController\.shared\.handleMemoryPressure\(\)/);

  // Verify controller exposes matching public API
  assert.match(controller, /public func handleMemoryPressure\(\)/);
});

test('GrassBagIosBridge standardizes thermalReliefLevel and syncs with IosRuntimeController', () => {
  const bridge = fs.readFileSync(BRIDGE_PATH, 'utf8');
  const controller = fs.readFileSync(RUNTIME_CONTROLLER_PATH, 'utf8');

  // Pure mapping helper ProcessInfo.ThermalState -> (thermalStatus, thermalReliefLevel)
  const mapFnMatch = bridge.match(
    /static func mapThermalState\(\s*_\s+state:\s*ProcessInfo\.ThermalState\s*\)\s*->\s*\(thermalStatus:\s*Int,\s*thermalReliefLevel:\s*Int\)\s*\{([\s\S]*?)\n  \}/,
  );
  assert.ok(mapFnMatch, 'mapThermalState pure mapping function must exist');
  const mapBody = mapFnMatch[1];
  assert.match(mapBody, /case \.nominal:\s*return \(0,\s*0\)/);
  assert.match(mapBody, /case \.fair:\s*return \(1,\s*1\)/);
  assert.match(mapBody, /case \.serious:\s*return \(2,\s*2\)/);
  assert.match(mapBody, /case \.critical:\s*return \(3,\s*3\)/);

  // currentPowerThermalMap outputs thermalReliefLevel & platform while preserving thermalStatus
  const mapSnapshotMatch = bridge.match(
    /private func currentPowerThermalMap\(\)\s*->\s*\[String:\s*Any\]\s*\{([\s\S]*?)\n  \}/,
  );
  assert.ok(mapSnapshotMatch, 'currentPowerThermalMap() must exist');
  const snapBody = mapSnapshotMatch[1];
  assert.match(snapBody, /Self\.mapThermalState\(ProcessInfo\.processInfo\.thermalState\)/);
  assert.match(snapBody, /"powerSaveMode":\s*lowPower/);
  assert.match(snapBody, /"thermalStatus":\s*mapped\.thermalStatus/);
  assert.match(snapBody, /"thermalReliefLevel":\s*reliefLevel/);
  assert.match(snapBody, /"shouldThrottleGlass":/);
  assert.match(snapBody, /"platform":\s*"ios"/);

  // Sync helper calls IosRuntimeController.shared.setThermalReliefLevel(...)
  const syncFnMatch = bridge.match(
    /private func syncAndSnapshotPowerThermal\(\)\s*->\s*\[String:\s*Any\]\s*\{([\s\S]*?)\n  \}/,
  );
  assert.ok(syncFnMatch, 'syncAndSnapshotPowerThermal() must exist');
  assert.match(
    syncFnMatch[1],
    /IosRuntimeController\.shared\.setThermalReliefLevel\(reliefLevel\)/,
  );

  // Notification observers + startup/stream init + status query all route through syncAndSnapshotPowerThermal()
  assert.match(
    bridge,
    /forName:\s*ProcessInfo\.thermalStateDidChangeNotification[\s\S]*?syncAndSnapshotPowerThermal\(\)[\s\S]*?emitEvent\("device\.power_thermal"/,
  );
  assert.match(
    bridge,
    /forName:\s*NSNotification\.Name\.NSProcessInfoPowerStateDidChange[\s\S]*?syncAndSnapshotPowerThermal\(\)[\s\S]*?emitEvent\("device\.power_thermal"/,
  );
  assert.match(
    bridge,
    /func onListen\([\s\S]*?syncAndSnapshotPowerThermal\(\)[\s\S]*?emitEvent\("device\.power_thermal"/,
  );
  assert.match(
    bridge,
    /case "device\.powerThermalStatus":\s*result\(syncAndSnapshotPowerThermal\(\)\)/,
  );

  // Verify controller exposes matching public API
  assert.match(controller, /public func setThermalReliefLevel\(_ level: Int\)/);
});

test('GrassBagIosBridge forwards expectedSha256 on runtime.upgradeAb', () => {
  const bridge = fs.readFileSync(BRIDGE_PATH, 'utf8');
  const controller = fs.readFileSync(RUNTIME_CONTROLLER_PATH, 'utf8');

  const upgradeCaseMatch = bridge.match(
    /case "runtime\.upgradeAb":([\s\S]*?)case "runtime\.rollback":/,
  );
  assert.ok(upgradeCaseMatch, 'runtime.upgradeAb case must exist');
  const body = upgradeCaseMatch[1];

  assert.match(body, /let expectedSha256 = args\["expectedSha256"\] as\? String/);
  assert.match(
    body,
    /IosRuntimeController\.shared\.performAbUpgrade\(\s*version:\s*version,\s*remoteUrl:\s*remoteUrl,\s*expectedSha256:\s*expectedSha256\s*\)/,
  );

  // Verify controller exposes matching public signature
  assert.match(
    controller,
    /public func performAbUpgrade\(\s*version:\s*String,\s*remoteUrl:\s*String\?,\s*expectedSha256:\s*String\?\s*=\s*nil,/,
  );
});

test('android-release.yml package_apple asserts embedded NodeMobile binary and no eager link from Runner', () => {
  const workflow = fs.readFileSync(RELEASE_WORKFLOW_PATH, 'utf8');
  const stepMatch = workflow.match(
    /id:\s*package_apple\n\s*run:\s*\|\n([\s\S]*?)(?:\n\s*-\s*name:|\n\s*$)/,
  );
  assert.ok(stepMatch, 'package_apple step must exist in android-release.yml');
  const stepBody = stepMatch[1];

  assert.match(
    stepBody,
    /ios_app="\$\{FLUTTER_WORKDIR\}\/build\/ios\/iphoneos\/Runner\.app"/,
    'package_apple must define ios_app pointing to Runner.app',
  );
  assert.match(
    stepBody,
    /test -f "\$\{ios_app\}\/Frameworks\/NodeMobile\.framework\/NodeMobile"/,
    'package_apple must assert NodeMobile.framework/NodeMobile is embedded',
  );
  assert.match(
    stepBody,
    /otool -L "\$\{ios_app\}\/Runner"/,
    'package_apple must inspect Runner dynamic library dependencies via otool -L',
  );
  assert.match(
    stepBody,
    /grep -q "NodeMobile\.framework"/,
    'package_apple must reject eager NodeMobile.framework linkage in Runner',
  );
  assert.match(
    stepBody,
    /ERROR:.*NodeMobile\.framework.*>&2/,
    'package_apple must print a clear error message to stderr when NodeMobile checks fail',
  );
});
