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
  checkRuntimeLocks,
  checkWorkflows,
  formatViolations,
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
    assert.equal(violations.length, 3);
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
