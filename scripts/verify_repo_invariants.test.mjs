import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  checkAndroidManifestSecurity,
  checkGbridgeAssetSync,
  checkKernelBoundary,
  checkRuntimeLocks,
  checkWorkflows,
  formatViolations,
  KERNEL_BOUNDARY_SCAN_DIRS,
  KERNEL_BOUNDARY_SCAN_FILES,
  LEGACY_KERNEL_DSH_IMPORT_ALLOWLIST,
  LEGACY_KERNEL_LITERAL_ALLOWLIST,
  verifyRepoInvariants,
} from './verify_repo_invariants.mjs';

const SCRIPT_PATH = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  'verify_repo_invariants.mjs',
);

function writeFixtureFile(rootDir, relPath, content) {
  const abs = path.join(rootDir, relPath);
  fs.mkdirSync(path.dirname(abs), { recursive: true });
  fs.writeFileSync(abs, content, 'utf8');
}

function createValidRepoFixture() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'grassbag-invariants-'));

  // 1. Valid workflow
  writeFixtureFile(
    dir,
    '.github/workflows/sample.yml',
    [
      'name: Sample Gate',
      '"on":',
      '  pull_request:',
      '    branches: [main]',
      'jobs:',
      '  verify:',
      '    if: >-',
      "      ${{ github.repository == 'moduqishi/grassbag' }}",
      '    runs-on: ubuntu-latest',
      '    steps:',
      '      - uses: actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803 # v6',
      '      - uses: actions/setup-node@v4',
      '        with:',
      "          node-version: '24'",
      '      - run: |',
      '          echo "hello"',
      '',
    ].join('\n'),
  );

  // 2. Valid runtime locks
  writeFixtureFile(
    dir,
    'runtime/runtime-lock.json',
    JSON.stringify(
      {
        schemaVersion: 4,
        arch: 'arm64',
        runtimeTag: 'runtime-arm64-r3',
        githubRepo: 'moduqishi/grassbag',
        containerVersion: 'Ubuntu 24.04.5 · r2',
        nodeVersion: '24.22.3',
        dshVersion: '0.3.0-rc.2',
        dshSpec: '@deepseek-ai/dsh@0.3.0-rc.2',
        mirrorPrefixes: ['https://gh-proxy.com/'],
        artifacts: {
          baseRootfs: {
            filename: 'base-arm64.gbag',
            sha256: 'a'.repeat(64),
            bytes: 1024,
          },
          engineInit: {
            filename: 'engine-init.gbag',
            sha256: 'b'.repeat(64),
            bytes: 2048,
          },
        },
        engineInstallPolicy: 'fresh-only',
      },
      null,
      2,
    ) + '\n',
  );

  writeFixtureFile(
    dir,
    'runtime/ios-runtime-lock.json',
    JSON.stringify(
      {
        schemaVersion: 4,
        platform: 'ios',
        arch: 'arm64',
        runtimeTag: 'ios-runtime-arm64-r1',
        githubRepo: 'moduqishi/grassbag',
        containerVersion: 'Alpine 3.21.3 aarch64 (iSH) · NodeMobile 24.24.0',
        alpineVersion: '3.21.3',
        nodeVersion: '24.24.0',
        dshVersion: '0.3.0-rc.2',
        dshSpec: '@deepseek-ai/dsh@0.3.0-rc.2',
        engineInstallPolicy: 'fresh-only',
        mirrorPrefixes: ['https://gh-proxy.com/'],
        artifacts: {
          baseRootfs: {
            filename: 'ios-alpine-arm64.gbag',
            sha256: 'c'.repeat(64),
            bytes: 4096,
          },
          engineInit: {
            filename: 'ios-engine-init.gbag',
            sha256: 'd'.repeat(64),
            bytes: 8192,
          },
        },
      },
      null,
      2,
    ) + '\n',
  );

  // 3. Valid packages/dsh-gbridge & bundling scripts
  writeFixtureFile(dir, 'packages/dsh-gbridge/package.json', '{"name":"dsh-gbridge","version":"0.2.11"}\n');
  writeFixtureFile(dir, 'packages/dsh-gbridge/cordis.patch.yml', '- insert: []\n');
  writeFixtureFile(dir, 'packages/dsh-gbridge/icon.svg', '<svg/>\n');
  writeFixtureFile(dir, 'packages/dsh-gbridge/lib/index.js', 'export default {};\n');
  writeFixtureFile(dir, 'packages/dsh-gbridge/locale/zh.json', '{}\n');
  writeFixtureFile(dir, 'packages/dsh-gbridge/presets/xiaomajiang/cordis.patch.yml', '- insert: []\n');
  writeFixtureFile(dir, 'packages/dsh-gbridge/skills/grassbag-miniapp-builder/SKILL.md', '# skill\n');

  writeFixtureFile(
    dir,
    'runtime/scripts/build-runtime-bundle.sh',
    [
      '#!/usr/bin/env bash',
      'BRIDGE_STAGE="$WORK_DIR/dsh-gbridge"',
      'cp -R "$ROOT_DIR/packages/dsh-gbridge/package.json" \\',
      '      "$ROOT_DIR/packages/dsh-gbridge/lib" \\',
      '      "$ROOT_DIR/packages/dsh-gbridge/locale" \\',
      '      "$ROOT_DIR/packages/dsh-gbridge/presets" \\',
      '      "$ROOT_DIR/packages/dsh-gbridge/skills" \\',
      '      "$ROOT_DIR/packages/dsh-gbridge/icon.svg" \\',
      '      "$BRIDGE_STAGE/"',
      'cat > "$BRIDGE_STAGE/cordis.patch.yml" <<\'EOF\'',
      '- insert: []',
      'EOF',
      '',
    ].join('\n'),
  );

  writeFixtureFile(
    dir,
    'runtime/scripts/build-ios-runtime-bundle.sh',
    [
      '#!/usr/bin/env bash',
      'BRIDGE_STAGE="$WORK_DIR/dsh-gbridge"',
      'cp "$ROOT_DIR/packages/dsh-gbridge/package.json" "$BRIDGE_STAGE/"',
      'cp -R "$ROOT_DIR/packages/dsh-gbridge/lib" "$BRIDGE_STAGE/lib"',
      'for dir in presets skills locale; do',
      '  cp -R "$ROOT_DIR/packages/dsh-gbridge/$dir" "$BRIDGE_STAGE/$dir"',
      'done',
      'for file in icon.svg cordis.patch.yml; do',
      '  cp "$ROOT_DIR/packages/dsh-gbridge/$file" "$BRIDGE_STAGE/$file"',
      'done',
      'for shim_file in "$ROOT_DIR"/runtime/shims/ios/*.mjs; do',
      '  [[ "$(basename "$shim_file")" == *.test.mjs ]] && continue',
      '  cp "$shim_file" "$SHIMS_STAGE/"',
      'done',
      'SHIMS_TAR="$OUT_DIR/ios-shims.gbag"',
      "tar --exclude='*.test.mjs' -C \"$SHIMS_STAGE\" -czf \"$SHIMS_TAR\" .",
      '',
    ].join('\n'),
  );

  writeFixtureFile(
    dir,
    'app/macos/Scripts/embed_dsh_gbridge.sh',
    [
      '#!/bin/sh',
      'set -eu',
      'SRC_DIR="${SRCROOT}/../../packages/dsh-gbridge"',
      'DST_DIR="${BUILT_PRODUCTS_DIR}/${CONTENTS_FOLDER_PATH}/Resources/dsh-gbridge"',
      'if [ ! -f "${SRC_DIR}/lib/index.js" ]; then',
      '  if [ "${CONFIGURATION:-}" = "Release" ] || [ "${CI:-}" = "true" ]; then',
      '    exit 1',
      '  fi',
      '  exit 0',
      'fi',
      'mkdir -p "${DST_DIR}"',
      'rm -rf "${DST_DIR}/lib" "${DST_DIR}/locale" "${DST_DIR}/presets" "${DST_DIR}/scripts" "${DST_DIR}/skills"',
      'cp -f "${SRC_DIR}/package.json" "${DST_DIR}/package.json"',
      'cp -f "${SRC_DIR}/cordis.patch.yml" "${DST_DIR}/cordis.patch.yml"',
      '[ -f "${SRC_DIR}/icon.svg" ] && cp -f "${SRC_DIR}/icon.svg" "${DST_DIR}/icon.svg"',
      'for sub in lib locale presets scripts skills; do',
      '  if [ -d "${SRC_DIR}/${sub}" ]; then',
      '    cp -R "${SRC_DIR}/${sub}" "${DST_DIR}/${sub}"',
      '  fi',
      'done',
      'find "${DST_DIR}" -type f -name "*.test.mjs" -delete 2>/dev/null || true',
      'if [ ! -f "${DST_DIR}/skills/grassbag-miniapp-builder/SKILL.md" ]; then',
      '  exit 1',
      'fi',
      '',
    ].join('\n'),
  );

  writeFixtureFile(
    dir,
    'scripts/pack_gbridge_plugin.mjs',
    [
      'export const REQUIRED_TARBALL_ENTRIES = [',
      "  'package/package.json',",
      "  'package/cordis.patch.yml',",
      "  'package/icon.svg',",
      "  'package/lib/index.js',",
      "  'package/presets/xiaomajiang/cordis.patch.yml',",
      "  'package/skills/grassbag-miniapp-builder/SKILL.md',",
      "  'package/locale/zh.json',",
      '];',
      '',
    ].join('\n'),
  );

  // 4. Valid AndroidManifest.xml
  writeFixtureFile(
    dir,
    'app/android/app/src/main/AndroidManifest.xml',
    [
      '<manifest xmlns:android="http://schemas.android.com/apk/res/android">',
      '  <application>',
      '    <!-- ACTION_NATIVE_SCHEDULE_ALARM & LOCKED_BOOT_COMPLETED comment should be ignored -->',
      '    <receiver',
      '        android:name=".GrassBagScheduleAlarmReceiver"',
      '        android:enabled="true"',
      '        android:exported="false" />',
      '    <receiver',
      '        android:name=".GrassBagBootReceiver"',
      '        android:enabled="true"',
      '        android:exported="true">',
      '      <intent-filter>',
      '        <action android:name="android.intent.action.BOOT_COMPLETED" />',
      '        <action android:name="android.intent.action.MY_PACKAGE_REPLACED" />',
      '      </intent-filter>',
      '    </receiver>',
      '  </application>',
      '</manifest>',
      '',
    ].join('\n'),
  );

  // 5. Valid kernel boundary layout (contracts, concrete adapter, clean UI/state/services)
  writeFixtureFile(
    dir,
    'app/lib/kernel/agent_kernel_port.dart',
    "import 'kernel_models.dart';\nabstract interface class AgentKernelPort {}\n",
  );
  writeFixtureFile(
    dir,
    'app/lib/kernel/kernel_models.dart',
    'class KernelRuntimeDescriptor { const KernelRuntimeDescriptor(); }\n',
  );
  writeFixtureFile(
    dir,
    'app/lib/kernel/dsh/dsh_kernel_adapter.dart',
    "// Concrete adapter is allowed to reference '@deepseek-ai/dsh' & 'llm-pi-ai' & 'cordis_run'.\nclass DshKernelAdapter {}\n",
  );
  writeFixtureFile(
    dir,
    'app/lib/ui/command/command_palette.dart',
    "import '../../kernel/agent_kernel_port.dart';\nclass CommandPalette {}\n",
  );
  writeFixtureFile(
    dir,
    'app/lib/state/dsh_catalog.dart',
    "export '../kernel/dsh/dsh_catalog.dart';\n",
  );
  writeFixtureFile(
    dir,
    'app/lib/services/dsh_registry_update.dart',
    "import '../kernel/kernel_models.dart';\nclass DshRegistryUpdate {}\n",
  );
  writeFixtureFile(
    dir,
    'app/lib/ui_adapter/mini_app_ai_skill.dart',
    "import '../kernel/agent_kernel_port.dart';\nclass GbMiniAppAiSkill {}\n",
  );
  writeFixtureFile(
    dir,
    'app/lib/data/grassbag_storage.dart',
    'class GrassBagStorage {}\n',
  );
  writeFixtureFile(
    dir,
    'app/lib/theme/grassbag_theme.dart',
    'class GrassBagTheme {}\n',
  );
  writeFixtureFile(
    dir,
    'app/lib/main.dart',
    "import 'ui_adapter/mini_app_ai_skill.dart';\nvoid main() {}\n",
  );

  return dir;
}

test('verifyRepoInvariants passes on the real repository', () => {
  const res = verifyRepoInvariants();
  assert.equal(res.ok, true, formatViolations(res.violations));
  assert.equal(res.violations.length, 0);
});

test('verifyRepoInvariants passes on a valid synthetic fixture and CLI exits 0', () => {
  const dir = createValidRepoFixture();
  try {
    const res = verifyRepoInvariants(dir);
    assert.equal(res.ok, true, formatViolations(res.violations));

    const cli = spawnSync(process.execPath, [SCRIPT_PATH, '--root', dir], { encoding: 'utf8' });
    assert.equal(cli.status, 0, cli.stderr);
    assert.match(cli.stdout, /所有仓库不变量校验通过/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ==================== 1. GitHub Actions 工作流完整性 ====================

test('checkWorkflows rejects known broken action SHA 11bd71901bbe5b1630ceea73d27597364c9afd00', () => {
  const dir = createValidRepoFixture();
  try {
    writeFixtureFile(
      dir,
      '.github/workflows/broken-sha.yml',
      [
        'name: Broken SHA',
        'on:',
        '  workflow_dispatch:',
        'jobs:',
        '  check:',
        '    runs-on: ubuntu-latest',
        '    steps:',
        '      - uses: actions/checkout@11bd71901bbe5b1630ceea73d27597364c9afd00',
        '',
      ].join('\n'),
    );

    const violations = checkWorkflows(dir);
    assert.equal(violations.length, 1);
    assert.equal(violations[0].file, '.github/workflows/broken-sha.yml');
    assert.equal(violations[0].line, 8);
    assert.match(violations[0].message, /11bd71901bbe5b1630ceea73d27597364c9afd00/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('checkWorkflows rejects malformed SHA pins (short SHA, uppercase SHA, typo SHA, missing @ref)', () => {
  const dir = createValidRepoFixture();
  try {
    writeFixtureFile(
      dir,
      '.github/workflows/bad-pins.yml',
      [
        'name: Bad Pins',
        'on: push',
        'jobs:',
        '  check:',
        '    runs-on: ubuntu-latest',
        '    steps:',
        '      - uses: actions/checkout@d23441a',
        '      - uses: actions/checkout@D23441A48E516B6C34AEA4FA41551A30E30AF803',
        '      - uses: actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af80g',
        '      - uses: actions/setup-node',
        '',
      ].join('\n'),
    );

    const violations = checkWorkflows(dir);
    assert.equal(violations.length, 4);
    assert.deepEqual(
      violations.map((v) => v.line),
      [7, 8, 9, 10],
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('checkWorkflows rejects invalid YAML structure (tabs, unclosed quotes, missing jobs/on, duplicate top keys, empty jobs)', () => {
  const dir = createValidRepoFixture();
  try {
    writeFixtureFile(
      dir,
      '.github/workflows/bad-yaml.yml',
      [
        'name: "Unclosed Name',
        '\tinvalid_tab_indent: true',
        '',
      ].join('\n'),
    );
    writeFixtureFile(
      dir,
      '.github/workflows/dup-and-empty-jobs.yml',
      [
        'name: First',
        'name: Duplicate',
        'on: push',
        'jobs:',
        '',
      ].join('\n'),
    );
    writeFixtureFile(dir, '.github/workflows/empty.yml', '   \n');

    const violations = checkWorkflows(dir);
    assert.ok(violations.some((v) => v.file === '.github/workflows/bad-yaml.yml' && /Tab/.test(v.message) && v.line === 2));
    assert.ok(violations.some((v) => v.file === '.github/workflows/bad-yaml.yml' && /未闭合/.test(v.message) && v.line === 1));
    assert.ok(violations.some((v) => v.file === '.github/workflows/bad-yaml.yml' && /缺少顶层触发器/.test(v.message)));
    assert.ok(violations.some((v) => v.file === '.github/workflows/bad-yaml.yml' && /缺少顶层任务定义/.test(v.message)));
    assert.ok(violations.some((v) => v.file === '.github/workflows/dup-and-empty-jobs.yml' && /重复键/.test(v.message) && v.line === 2));
    assert.ok(violations.some((v) => v.file === '.github/workflows/dup-and-empty-jobs.yml' && /未定义任何有效 job/.test(v.message) && v.line === 4));
    assert.ok(violations.some((v) => v.file === '.github/workflows/empty.yml' && /为空/.test(v.message) && v.line === 1));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ==================== 2. 运行时锁文件元数据完整性 ====================

test('checkRuntimeLocks allows explicit SHA-256 placeholders while enforcing 64-hex for real hashes', () => {
  const dir = createValidRepoFixture();
  try {
    const lockPath = path.join(dir, 'runtime/runtime-lock.json');
    const lock = JSON.parse(fs.readFileSync(lockPath, 'utf8'));
    lock.artifacts.baseRootfs.sha256 = 'PENDING';
    lock.artifacts.baseRootfs.bytes = 0;
    fs.writeFileSync(lockPath, JSON.stringify(lock, null, 2) + '\n', 'utf8');

    assert.deepEqual(checkRuntimeLocks(dir), []);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('checkRuntimeLocks rejects invalid JSON, missing fields, mismatched dshSpec, and bad SHA-256', () => {
  const dir = createValidRepoFixture();
  try {
    // 破坏 Android 锁文件为非法 JSON
    writeFixtureFile(dir, 'runtime/runtime-lock.json', '{ invalid json');

    // 破坏 iOS 锁文件：缺少 alpineVersion、dshSpec 不匹配、SHA-256 大写、SHA-256 长度错误
    const iosPath = path.join(dir, 'runtime/ios-runtime-lock.json');
    const iosLock = JSON.parse(fs.readFileSync(iosPath, 'utf8'));
    delete iosLock.alpineVersion;
    iosLock.dshSpec = '@deepseek-ai/dsh@9.9.9';
    iosLock.artifacts.baseRootfs.sha256 = 'A'.repeat(64);
    iosLock.artifacts.engineInit.sha256 = 'deadbeef';
    fs.writeFileSync(iosPath, JSON.stringify(iosLock, null, 2) + '\n', 'utf8');

    const violations = checkRuntimeLocks(dir);
    assert.ok(violations.some((v) => v.file === 'runtime/runtime-lock.json' && /JSON 解析失败/.test(v.message)));
    assert.ok(violations.some((v) => v.file === 'runtime/ios-runtime-lock.json' && /alpineVersion/.test(v.message)));
    assert.ok(violations.some((v) => v.file === 'runtime/ios-runtime-lock.json' && /dshSpec/.test(v.message)));
    assert.ok(
      violations.some(
        (v) => v.file === 'runtime/ios-runtime-lock.json' && /baseRootfs\.sha256/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'runtime/ios-runtime-lock.json' && /engineInit\.sha256/.test(v.message),
      ),
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ==================== 3. 打包脚本与 dsh-gbridge 核心资产同步 ====================

test('checkGbridgeAssetSync catches missing core assets in Android/iOS bundle scripts and pack script', () => {
  const dir = createValidRepoFixture();
  try {
    // Android 脚本遗漏 skills
    const androidPath = path.join(dir, 'runtime/scripts/build-runtime-bundle.sh');
    fs.writeFileSync(
      androidPath,
      fs.readFileSync(androidPath, 'utf8').replace('"$ROOT_DIR/packages/dsh-gbridge/skills" \\\n', ''),
      'utf8',
    );

    // iOS 脚本遗漏 presets 与 icon.svg，且移除 tar --exclude='*.test.mjs' 并盲拷 *.mjs
    const iosPath = path.join(dir, 'runtime/scripts/build-ios-runtime-bundle.sh');
    fs.writeFileSync(
      iosPath,
      fs
        .readFileSync(iosPath, 'utf8')
        .replace('for dir in presets skills locale; do', 'for dir in skills locale; do')
        .replace('for file in icon.svg cordis.patch.yml; do', 'for file in cordis.patch.yml; do')
        .replace(
          'for shim_file in "$ROOT_DIR"/runtime/shims/ios/*.mjs; do\n  [[ "$(basename "$shim_file")" == *.test.mjs ]] && continue\n  cp "$shim_file" "$SHIMS_STAGE/"\ndone',
          'cp "$ROOT_DIR"/runtime/shims/ios/*.mjs "$SHIMS_STAGE/"',
        )
        .replace("--exclude='*.test.mjs' ", ''),
      'utf8',
    );

    // macOS 脚本遗漏 skills、移除 *.test.mjs 排除、移除 SKILL.md 校验且缺少 Release/CI 非零退出
    const macosPath = path.join(dir, 'app/macos/Scripts/embed_dsh_gbridge.sh');
    fs.writeFileSync(
      macosPath,
      fs
        .readFileSync(macosPath, 'utf8')
        .replace('for sub in lib locale presets scripts skills; do', 'for sub in lib locale presets scripts; do')
        .replace('find "${DST_DIR}" -type f -name "*.test.mjs" -delete 2>/dev/null || true\n', '')
        .replace('if [ ! -f "${DST_DIR}/skills/grassbag-miniapp-builder/SKILL.md" ]; then\n  exit 1\nfi\n', '')
        .replace('  if [ "${CONFIGURATION:-}" = "Release" ] || [ "${CI:-}" = "true" ]; then\n    exit 1\n  fi\n', ''),
      'utf8',
    );

    // pack_gbridge_plugin.mjs 遗漏 skills 并包含一个不存在的文件
    const packPath = path.join(dir, 'scripts/pack_gbridge_plugin.mjs');
    fs.writeFileSync(
      packPath,
      fs
        .readFileSync(packPath, 'utf8')
        .replace("  'package/skills/grassbag-miniapp-builder/SKILL.md',\n", "  'package/lib/nonexistent.js',\n"),
      'utf8',
    );

    const violations = checkGbridgeAssetSync(dir);
    assert.ok(
      violations.some(
        (v) => v.file === 'runtime/scripts/build-runtime-bundle.sh' && /"skills"/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'runtime/scripts/build-ios-runtime-bundle.sh' && /"presets"/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'runtime/scripts/build-ios-runtime-bundle.sh' && /"icon\.svg"/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'runtime/scripts/build-ios-runtime-bundle.sh' && /tar --exclude/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'runtime/scripts/build-ios-runtime-bundle.sh' && /直接通配符复制/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/macos/Scripts/embed_dsh_gbridge.sh' && /"skills"/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/macos/Scripts/embed_dsh_gbridge.sh' && /\*\.test\.mjs/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/macos/Scripts/embed_dsh_gbridge.sh' &&
          /SKILL\.md/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/macos/Scripts/embed_dsh_gbridge.sh' &&
          /Release\/CI/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'scripts/pack_gbridge_plugin.mjs' && /"skills"/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'scripts/pack_gbridge_plugin.mjs' && /nonexistent\.js/.test(v.message),
      ),
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('checkGbridgeAssetSync flags newly added runtime directory under packages/dsh-gbridge not yet synced', () => {
  const dir = createValidRepoFixture();
  try {
    writeFixtureFile(dir, 'packages/dsh-gbridge/templates/default.json', '{}\n');
    const violations = checkGbridgeAssetSync(dir);
    assert.equal(violations.length, 4);
    assert.ok(violations.every((v) => /"templates"/.test(v.message)));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ==================== 4. AndroidManifest.xml 安全基线守卫 ====================

test('checkAndroidManifestSecurity rejects exported alarm receiver and forbidden boot receiver actions', () => {
  const dir = createValidRepoFixture();
  try {
    writeFixtureFile(
      dir,
      'app/android/app/src/main/AndroidManifest.xml',
      [
        '<manifest xmlns:android="http://schemas.android.com/apk/res/android">',
        '  <application>',
        '    <receiver',
        '        android:name=".GrassBagScheduleAlarmReceiver"',
        '        android:enabled="true"',
        '        android:exported="true" />',
        '    <receiver',
        '        android:name=".GrassBagBootReceiver"',
        '        android:enabled="true"',
        '        android:exported="true">',
        '      <intent-filter>',
        '        <action android:name="android.intent.action.BOOT_COMPLETED" />',
        '        <action android:name="android.intent.action.LOCKED_BOOT_COMPLETED" />',
        '        <action android:name="dev.grassbag.grassbag.ACTION_NATIVE_SCHEDULE_ALARM" />',
        '      </intent-filter>',
        '    </receiver>',
        '  </application>',
        '</manifest>',
        '',
      ].join('\n'),
    );

    const violations = checkAndroidManifestSecurity(dir);
    assert.equal(violations.length, 3);
    assert.ok(
      violations.some(
        (v) => /GrassBagScheduleAlarmReceiver/.test(v.message) && v.line === 6,
      ),
    );
    assert.ok(
      violations.some(
        (v) => /LOCKED_BOOT_COMPLETED/.test(v.message) && v.line === 13,
      ),
    );
    assert.ok(
      violations.some(
        (v) => /ACTION_NATIVE_SCHEDULE_ALARM/.test(v.message) && v.line === 14,
      ),
    );

    // 验证 CLI 以非零退出码返回并打印精确文件、行号与修复指引
    const cli = spawnSync(process.execPath, [SCRIPT_PATH, '--root', dir], { encoding: 'utf8' });
    assert.equal(cli.status, 1);
    assert.match(cli.stderr, /AndroidManifest\.xml:6/);
    assert.match(cli.stderr, /AndroidManifest\.xml:13/);
    assert.match(cli.stderr, /AndroidManifest\.xml:14/);
    assert.match(cli.stderr, /修复:/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('checkAndroidManifestSecurity rejects missing android:exported on GrassBagScheduleAlarmReceiver', () => {
  const dir = createValidRepoFixture();
  try {
    writeFixtureFile(
      dir,
      'app/android/app/src/main/AndroidManifest.xml',
      [
        '<manifest xmlns:android="http://schemas.android.com/apk/res/android">',
        '  <application>',
        '    <receiver android:name=".GrassBagScheduleAlarmReceiver" />',
        '    <receiver android:name=".GrassBagBootReceiver" android:exported="true" />',
        '  </application>',
        '</manifest>',
        '',
      ].join('\n'),
    );

    const violations = checkAndroidManifestSecurity(dir);
    assert.equal(violations.length, 1);
    assert.equal(violations[0].line, 3);
    assert.match(violations[0].message, /android:exported="false"/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ==================== 5. 内核连接层架构边界守卫 ====================

test('checkKernelBoundary passes on clean UI/state/services and skips app/lib/kernel/dsh/**', () => {
  const dir = createValidRepoFixture();
  try {
    const violations = checkKernelBoundary(dir);
    assert.deepEqual(violations, []);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('checkKernelBoundary rejects direct kernel/dsh imports in new UI or service files', () => {
  const dir = createValidRepoFixture();
  try {
    writeFixtureFile(
      dir,
      'app/lib/ui/features/new_widget.dart',
      [
        "import '../../kernel/agent_kernel_port.dart';",
        "import '../../kernel/dsh/dsh_provider_codec.dart';",
        "import 'package:grassbag/kernel/dsh/dsh_kernel_adapter.dart';",
        'class NewWidget {}',
        '',
      ].join('\n'),
    );
    writeFixtureFile(
      dir,
      'app/lib/services/new_service.dart',
      [
        "import '../kernel/dsh/dsh_runtime_descriptor.dart';",
        'class NewService {}',
        '',
      ].join('\n'),
    );

    const violations = checkKernelBoundary(dir);
    assert.equal(violations.length, 3);
    assert.ok(
      violations.some(
        (v) =>
          v.rule === 'kernel-boundary' &&
          v.file === 'app/lib/ui/features/new_widget.dart' &&
          v.line === 2 &&
          /dsh_provider_codec\.dart/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/ui/features/new_widget.dart' &&
          v.line === 3 &&
          /dsh_kernel_adapter\.dart/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/services/new_service.dart' &&
          v.line === 1 &&
          /dsh_runtime_descriptor\.dart/.test(v.message),
      ),
    );

    const cli = spawnSync(process.execPath, [SCRIPT_PATH, '--root', dir], { encoding: 'utf8' });
    assert.equal(cli.status, 1);
    assert.match(cli.stderr, /new_widget\.dart:2/);
    assert.match(cli.stderr, /agent_kernel_port\.dart/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('checkKernelBoundary rejects hardcoded DSH/Cordis protocol literals in new and decoupled files', () => {
  const dir = createValidRepoFixture();
  try {
    writeFixtureFile(
      dir,
      'app/lib/ui/command/bad_command.dart',
      [
        "const ns = 'llm-pi-ai';",
        "const wire = 'cordis_run';",
        "const pkg = '@deepseek-ai/dsh';",
        "const cookie = 'dsh-auth-session';",
        "const pathHint = '~/.dsh/settings.json';",
        '',
      ].join('\n'),
    );
    // Previously allowlisted file (now cleared in A7) must reject ALL forbidden literals
    writeFixtureFile(
      dir,
      'app/lib/ui/chat/composer_bar.dart',
      [
        "const reintroducedLegacy = 'ui-conversation';",
        "const newlyIntroduced = 'agent-preset-registry';",
        '',
      ].join('\n'),
    );
    // Kernel contract file must never import dsh/ or hardcode protocol literals
    writeFixtureFile(
      dir,
      'app/lib/kernel/agent_kernel_port.dart',
      [
        "import 'dsh/dsh_kernel_adapter.dart';",
        "const bad = 'llm-deepseek';",
        '',
      ].join('\n'),
    );

    const violations = checkKernelBoundary(dir);
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/command/bad_command.dart' && v.line === 1 && /llm-pi-ai/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/command/bad_command.dart' && v.line === 2 && /cordis_run/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/command/bad_command.dart' && v.line === 3 && /@deepseek-ai\/dsh/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/command/bad_command.dart' && v.line === 4 && /dsh-auth-/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/command/bad_command.dart' && v.line === 5 && /~\/\.dsh\//.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/ui/chat/composer_bar.dart' &&
          v.line === 1 &&
          /ui-conversation/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/ui/chat/composer_bar.dart' &&
          v.line === 2 &&
          /agent-preset-registry/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/kernel/agent_kernel_port.dart' &&
          v.line === 1 &&
          /dsh_kernel_adapter\.dart/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/kernel/agent_kernel_port.dart' &&
          v.line === 2 &&
          /llm-deepseek/.test(v.message),
      ),
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('LEGACY_KERNEL_LITERAL_ALLOWLIST is permanently zero (A7 milestone) and rejects re-introduced literals', () => {
  assert.equal(LEGACY_KERNEL_LITERAL_ALLOWLIST.size, 0);
  assert.deepEqual([...LEGACY_KERNEL_LITERAL_ALLOWLIST.keys()], []);
  assert.equal(LEGACY_KERNEL_LITERAL_ALLOWLIST.has('app/lib/ui/chat/composer_bar.dart'), false);
  assert.equal(LEGACY_KERNEL_LITERAL_ALLOWLIST.has('app/lib/ui/settings/settings_page.dart'), false);
  assert.equal(LEGACY_KERNEL_LITERAL_ALLOWLIST.has('app/lib/ui/chat/turn_process_widget.dart'), false);
  assert.equal(LEGACY_KERNEL_LITERAL_ALLOWLIST.has('app/lib/services/native_bridge.dart'), false);

  const dir = createValidRepoFixture();
  try {
    writeFixtureFile(
      dir,
      'app/lib/ui/chat/composer_bar.dart',
      "const convNs = 'ui-conversation';\n",
    );
    writeFixtureFile(
      dir,
      'app/lib/ui/common/grassbag_sheets.dart',
      "const hint = '~/.dsh/gbridge-lan-token';\n",
    );
    writeFixtureFile(
      dir,
      'app/lib/ui/features/presets_manager_page.dart',
      "const sample = '@deepseek-ai/dsh-agent-preset';\n",
    );
    writeFixtureFile(
      dir,
      'app/lib/ui/web/remote_web_login_page.dart',
      "/// mints a dsh-auth-* cookie\nclass RemoteWebLoginPage {}\n",
    );
    writeFixtureFile(
      dir,
      'app/lib/ui/web/web_ssl_utils.dart',
      "const prefix = 'dsh-auth-';\n",
    );
    writeFixtureFile(
      dir,
      'app/lib/state/domain_models.dart',
      "/// @deepseek-ai/dsh mcp-manager\nclass DomainModel {}\n",
    );
    writeFixtureFile(
      dir,
      'app/lib/ui/chat/turn_process_widget.dart',
      "/// @deepseek-ai/dsh-client-ui-chat\nclass TurnProcessWidget {}\n",
    );
    writeFixtureFile(
      dir,
      'app/lib/services/native_bridge.dart',
      "const pkg = '@deepseek-ai/dsh';\n",
    );
    writeFixtureFile(
      dir,
      'app/lib/ui/settings/settings_page.dart',
      [
        "const pkg = '@deepseek-ai/dsh';",
        "const mcp = 'mcp-manager';",
        "const loop = 'agent-loop';",
        "const profile = '~/.dsh/profiles/desktop';",
        '',
      ].join('\n'),
    );

    const violations = checkKernelBoundary(dir);
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/chat/composer_bar.dart' && /ui-conversation/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/common/grassbag_sheets.dart' && /~\/\.dsh\//.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/features/presets_manager_page.dart' && /@deepseek-ai\/dsh/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/web/remote_web_login_page.dart' && /dsh-auth-/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/web/web_ssl_utils.dart' && /dsh-auth-/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/state/domain_models.dart' && /@deepseek-ai\/dsh/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/state/domain_models.dart' && /mcp-manager/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/chat/turn_process_widget.dart' && /@deepseek-ai\/dsh/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/chat/turn_process_widget.dart' && /ui-chat/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/services/native_bridge.dart' && /@deepseek-ai\/dsh/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/settings/settings_page.dart' && /@deepseek-ai\/dsh/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/settings/settings_page.dart' && /mcp-manager/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/settings/settings_page.dart' && /agent-loop/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) => v.file === 'app/lib/ui/settings/settings_page.dart' && /~\/\.dsh\//.test(v.message),
      ),
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('checkKernelBoundary covers ui_adapter, data, theme, main.dart and any new app/lib directory (R48-A5)', () => {
  assert.ok(KERNEL_BOUNDARY_SCAN_DIRS.includes('app/lib/ui_adapter'));
  assert.ok(KERNEL_BOUNDARY_SCAN_DIRS.includes('app/lib/data'));
  assert.ok(KERNEL_BOUNDARY_SCAN_DIRS.includes('app/lib/theme'));
  assert.ok(KERNEL_BOUNDARY_SCAN_FILES.includes('app/lib/main.dart'));
  assert.equal(LEGACY_KERNEL_DSH_IMPORT_ALLOWLIST.has('app/lib/main.dart'), false);
  assert.equal(LEGACY_KERNEL_DSH_IMPORT_ALLOWLIST.has('app/lib/ui_adapter/mini_app_io_io.dart'), false);
  assert.equal(LEGACY_KERNEL_DSH_IMPORT_ALLOWLIST.has('app/lib/ui_adapter/mini_app_ai_skill.dart'), false);

  const dir = createValidRepoFixture();
  try {
    writeFixtureFile(
      dir,
      'app/lib/ui_adapter/mini_app_io_io.dart',
      [
        "import '../kernel/dsh/dsh_runtime_descriptor.dart';",
        'void bad() {}',
        '',
      ].join('\n'),
    );
    writeFixtureFile(
      dir,
      'app/lib/ui_adapter/mini_app_ai_skill.dart',
      [
        "import 'package:grassbag/kernel/dsh/dsh_runtime_descriptor.dart';",
        "const leakedPath = '~/.dsh/skills';",
        '',
      ].join('\n'),
    );
    writeFixtureFile(
      dir,
      'app/lib/data/bad_storage.dart',
      [
        "import '../kernel/dsh/dsh_kernel_adapter.dart';",
        'class BadStorage {}',
        '',
      ].join('\n'),
    );
    writeFixtureFile(
      dir,
      'app/lib/theme/bad_theme.dart',
      [
        "const ns = 'ui-theme';",
        'class BadTheme {}',
        '',
      ].join('\n'),
    );
    writeFixtureFile(
      dir,
      'app/lib/main.dart',
      [
        "import 'kernel/dsh/dsh_kernel_adapter.dart';",
        'void main() {}',
        '',
      ].join('\n'),
    );
    writeFixtureFile(
      dir,
      'app/lib/future_layer/rogue_client.dart',
      [
        "import '../kernel/dsh/dsh_provider_codec.dart';",
        'class RogueClient {}',
        '',
      ].join('\n'),
    );

    const res = verifyRepoInvariants(dir);
    assert.equal(res.ok, false);
    const violations = res.checks.kernelBoundary;

    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/ui_adapter/mini_app_io_io.dart' &&
          v.line === 1 &&
          /dsh_runtime_descriptor\.dart/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/ui_adapter/mini_app_ai_skill.dart' &&
          v.line === 1 &&
          /dsh_runtime_descriptor\.dart/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/ui_adapter/mini_app_ai_skill.dart' &&
          v.line === 2 &&
          /~\/\.dsh\//.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/data/bad_storage.dart' &&
          v.line === 1 &&
          /dsh_kernel_adapter\.dart/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/theme/bad_theme.dart' &&
          v.line === 1 &&
          /ui-theme/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/main.dart' &&
          v.line === 1 &&
          /dsh_kernel_adapter\.dart/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/future_layer/rogue_client.dart' &&
          v.line === 1 &&
          /dsh_provider_codec\.dart/.test(v.message),
      ),
    );

    const cli = spawnSync(process.execPath, [SCRIPT_PATH, '--root', dir], { encoding: 'utf8' });
    assert.equal(cli.status, 1);
    assert.match(cli.stderr, /mini_app_io_io\.dart:1/);
    assert.match(cli.stderr, /mini_app_ai_skill\.dart:1/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('checkKernelBoundary enforces bidirectional guard against kernel/hermes/* imports and Hermes private literals (Item #357 M2)', () => {
  assert.equal(LEGACY_KERNEL_DSH_IMPORT_ALLOWLIST.has('app/lib/state/app_state.dart'), false);
  assert.equal(LEGACY_KERNEL_DSH_IMPORT_ALLOWLIST.has('app/lib/ui/sdui/schemastery_form.dart'), false);
  assert.equal(LEGACY_KERNEL_LITERAL_ALLOWLIST.size, 0);

  const dir = createValidRepoFixture();
  try {
    // Concrete Hermes adapter inside app/lib/kernel/hermes/** IS allowed to reference Hermes literals
    writeFixtureFile(
      dir,
      'app/lib/kernel/hermes/hermes_kernel_adapter.dart',
      [
        "const authPath = '/auth/native/authorize';",
        "const pwPath = '/auth/password-login';",
        "const pkce = 'hermes_session_pkce';",
        "const proto = 'hermes-gateway-v1';",
        "const loginHeader = 'X-Hermes-Login-Id';",
        "const bgHeader = 'X-Hermes-Background';",
        "const cfg = '~/.hermes/config.yaml';",
        "const envKey = 'HERMES_DASHBOARD_SESSION_TOKEN';",
        'class HermesKernelAdapter {}',
        '',
      ].join('\n'),
    );
    // kernel_registry.dart inside app/lib/kernel/ IS allowed to wire concrete adapters
    writeFixtureFile(
      dir,
      'app/lib/kernel/kernel_registry.dart',
      [
        "import 'dsh/dsh_kernel_adapter.dart';",
        "import 'hermes/hermes_kernel_adapter.dart';",
        'class KernelRegistry {}',
        '',
      ].join('\n'),
    );
    // State / UI importing kernel/kernel_registry.dart IS allowed
    writeFixtureFile(
      dir,
      'app/lib/state/clean_registry_consumer.dart',
      [
        "import '../kernel/agent_kernel_port.dart';",
        "import '../kernel/kernel_models.dart';",
        "import '../kernel/kernel_registry.dart';",
        'class CleanConsumer {}',
        '',
      ].join('\n'),
    );

    assert.deepEqual(checkKernelBoundary(dir), []);

    // Now inject forbidden concrete kernel imports & Hermes protocol literals outside app/lib/kernel/**
    writeFixtureFile(
      dir,
      'app/lib/state/app_state.dart',
      [
        "import '../kernel/dsh/dsh_kernel_adapter.dart';",
        "import '../kernel/hermes/hermes_kernel_adapter.dart';",
        'class BadAppState {}',
        '',
      ].join('\n'),
    );
    writeFixtureFile(
      dir,
      'app/lib/ui/common/bad_hermes_login.dart',
      [
        "import 'package:grassbag/kernel/hermes/hermes_auth.dart';",
        "import '../../kernel/future_engine/adapter.dart';",
        "const a = '/auth/native/authorize';",
        "const b = '/auth/password-login';",
        "const c = 'hermes_session_pkce';",
        "const d = 'hermes-gateway-v1';",
        "const e = 'X-Hermes-Login-Id';",
        "const f = 'X-Hermes-Background';",
        "const g = '~/.hermes/config.yaml';",
        "const h = 'HERMES_DASHBOARD_SESSION_TOKEN';",
        '',
      ].join('\n'),
    );
    // Contract file must also reject hermes/* imports & Hermes literals while allowing package: imports
    writeFixtureFile(
      dir,
      'app/lib/kernel/agent_kernel_port.dart',
      [
        "import 'package:gbridge_client/gbridge_client.dart';",
        "import 'hermes/hermes_kernel_adapter.dart';",
        "const leaked = 'hermes-gateway-v1';",
        '',
      ].join('\n'),
    );
    // Even legacy DSH allowlisted file MUST NOT import kernel/hermes/*
    writeFixtureFile(
      dir,
      'app/lib/state/dsh_catalog.dart',
      [
        "export '../kernel/dsh/dsh_catalog.dart';",
        "import '../kernel/hermes/hermes_kernel_adapter.dart';",
        '',
      ].join('\n'),
    );

    const violations = checkKernelBoundary(dir);

    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/state/app_state.dart' &&
          v.line === 1 &&
          /dsh_kernel_adapter\.dart/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/state/app_state.dart' &&
          v.line === 2 &&
          /hermes_kernel_adapter\.dart/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/ui/common/bad_hermes_login.dart' &&
          v.line === 1 &&
          /hermes_auth\.dart/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/ui/common/bad_hermes_login.dart' &&
          v.line === 2 &&
          /future_engine\/adapter\.dart/.test(v.message),
      ),
    );
    for (const [idx, lit] of [
      '/auth/native/authorize',
      '/auth/password-login',
      'hermes_session_pkce',
      'hermes-gateway-v1',
      'X-Hermes-Login-Id',
      'X-Hermes-Background',
      '~/.hermes/',
      'HERMES_DASHBOARD_SESSION_TOKEN',
    ].entries()) {
      assert.ok(
        violations.some(
          (v) =>
            v.file === 'app/lib/ui/common/bad_hermes_login.dart' &&
            v.line === idx + 3 &&
            v.message.includes(lit),
        ),
        `Expected violation for Hermes literal "${lit}" at line ${idx + 3}`,
      );
    }
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/kernel/agent_kernel_port.dart' &&
          v.line === 2 &&
          /hermes_kernel_adapter\.dart/.test(v.message),
      ),
    );
    assert.ok(
      !violations.some(
        (v) =>
          v.file === 'app/lib/kernel/agent_kernel_port.dart' &&
          v.line === 1,
      ),
      'Contract file importing package:gbridge_client must NOT be flagged',
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/kernel/agent_kernel_port.dart' &&
          v.line === 3 &&
          /hermes-gateway-v1/.test(v.message),
      ),
    );
    assert.ok(
      violations.some(
        (v) =>
          v.file === 'app/lib/state/dsh_catalog.dart' &&
          v.line === 2 &&
          /hermes_kernel_adapter\.dart/.test(v.message),
      ),
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
