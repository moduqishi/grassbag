import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const script = fileURLToPath(new URL('./generate_release_notes.mjs', import.meta.url));

function render(t, runtime, ios = false, extra = []) {
  const cwd = mkdtempSync(join(tmpdir(), 'grassbag-release-notes-'));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  execFileSync('git', ['init', '-q'], { cwd });
  execFileSync('git', ['-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
    'commit', '-qm', 'fixture', '--allow-empty'], { cwd });
  const args = ['--output', 'notes.md'];
  if (runtime) {
    writeFileSync(join(cwd, 'runtime.json'), typeof runtime === 'string' ? runtime : JSON.stringify(runtime));
    args.push('--runtime-manifest', 'runtime.json');
  }
  if (ios) args.push('--ios-name', 'unsigned.ipa');
  execFileSync(process.execPath, [script, ...args, ...extra], { cwd });
  return readFileSync(join(cwd, 'notes.md'), 'utf8');
}

test('attributes downloadable runtime details only to Android in a multi-platform release', (t) => {
  const notes = render(t, {
    schemaVersion: 4, arch: 'arm64', delivery: 'remote', runtimeTag: 'android-fixture', containerVersion: 'Ubuntu fixture',
    nodeVersion: 'fixture-node', dshVersion: 'fixture-dsh',
    artifacts: { baseRootfs: { bytes: 1024 * 1024 }, engineInit: { bytes: 1024 * 1024 } },
  }, true);
  assert.match(notes, /^- 目标架构：`Android arm64-v8a · iOS \/ iPadOS arm64`$/m);
  assert.match(notes, /^- Android 本机运行时（按需在线下载）：.*Ubuntu fixture.*android-fixture.*约 2 MB/m);
  assert.match(notes, /^- iPhone \/ iPad：IPA 需自行签名。本机首次运行可能需要下载引擎，也可连接远程主机。$/m);
  assert.equal(notes.split('Ubuntu fixture').length, 2);
  assert.doesNotMatch(notes, /^- 本机运行时/m);
});

test('labels bundled Android runtime and omits iPhone/iPad guidance without an IPA', (t) => {
  const notes = render(t, { schemaVersion: 4, arch: 'arm64', delivery: 'bundled', containerVersion: 'Android fixture',
    artifacts: { baseRootfs: { bytes: 1 }, engineInit: { bytes: 1 } } });
  assert.match(notes, /^- Android 内置运行时：.*Android fixture/m);
  assert.doesNotMatch(notes, /^- iPhone \/ iPad：/m);
});

test('includes iPhone/iPad guidance independently of Android manifest availability', (t) => {
  const notes = render(t, null, true);
  assert.match(notes, /^- iPhone \/ iPad：IPA 需自行签名。/m);
  assert.doesNotMatch(notes, /Ubuntu|MB|Android 本机运行时|Android 内置运行时/);
});

test('does not infer an Android target from an invalid manifest in an IPA-only release', (t) => {
  const notes = render(t, '{invalid', true);
  assert.match(notes, /^- 目标架构：`iOS \/ iPadOS arm64`$/m);
});

test('lists only the actual macOS target when there is only a desktop asset', (t) => {
  const notes = render(t, null, false, ['--macos-name', 'desktop.zip']);
  assert.match(notes, /^- 目标架构：`macOS Universal`$/m);
});

test('omits target architecture with no asset or readable runtime manifest', (t) => {
  assert.doesNotMatch(render(t), /^- 目标架构：/m);
});

test('lists Android for an APK even without a runtime manifest', (t) => {
  const notes = render(t, null, false, ['--apk-name', 'app.apk']);
  assert.match(notes, /^- 目标架构：`Android arm64-v8a`$/m);
});

test('rejects empty JSON and iOS runtime-shaped metadata as Android inputs', (t) => {
  for (const runtime of [{}, {
    schemaVersion: 4, arch: 'arm64', platform: 'ios', delivery: 'remote',
    artifacts: { baseRootfs: { bytes: 1 }, engineInit: { bytes: 1 } },
  }]) {
    const notes = render(t, runtime, true);
    assert.match(notes, /^- 目标架构：`iOS \/ iPadOS arm64`$/m);
    assert.doesNotMatch(notes, /^- Android .*运行时/m);
  }
});
