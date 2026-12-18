import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  evaluateReleaseGate,
  findLatestStableTag,
  hasSkipReleaseDirective,
  isReleaseRelevantFile,
  parseSemverTag,
} from './check_release_schedule_gate.mjs';

const SCRIPT_PATH = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  'check_release_schedule_gate.mjs',
);

function git(cwd, ...args) {
  return execFileSync('git', args, { cwd, encoding: 'utf8' }).trim();
}

function writeAndCommit(repoDir, files, message) {
  for (const [relPath, content] of Object.entries(files)) {
    const absPath = path.join(repoDir, relPath);
    fs.mkdirSync(path.dirname(absPath), { recursive: true });
    fs.writeFileSync(absPath, content, 'utf8');
    git(repoDir, 'add', relPath);
  }
  git(repoDir, 'commit', '-m', message);
}

function createTempRepo() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-release-gate-test-'));
  git(dir, 'init', '-b', 'main');
  git(dir, 'config', 'user.name', 'Test Bot');
  git(dir, 'config', 'user.email', 'test@example.com');
  writeAndCommit(
    dir,
    {
      'app/lib/main.dart': 'void main() {}\n',
      'README.md': '# GrassBag\n',
    },
    'chore: initial commit',
  );
  return dir;
}

test('parseSemverTag and findLatestStableTag sort strictly by numeric semver descending', () => {
  assert.deepEqual(parseSemverTag('v2.10.3'), {
    tag: 'v2.10.3',
    major: 2,
    minor: 10,
    patch: 3,
  });
  assert.equal(parseSemverTag('v2.10.3-rc.1'), null);
  assert.equal(parseSemverTag('beta-v2.10.3'), null);
  assert.equal(parseSemverTag('runtime-20260401'), null);

  assert.equal(
    findLatestStableTag([
      'v2.9.9',
      'v2.10.0',
      'v2.2.1',
      'v10.0.0-beta.1',
      'beta-v99.0.0',
      'runtime-20260401',
    ]),
    'v2.10.0',
  );
  assert.equal(findLatestStableTag(['runtime-20260401', 'beta-v1.0.0']), null);
  assert.equal(findLatestStableTag([]), null);
});

test('isReleaseRelevantFile matches client/runtime/plugin code and excludes docs/tests/site', () => {
  const shouldTrigger = [
    'app/lib/main.dart',
    'app/pubspec.yaml',
    'packages/dsh-gbridge/lib/index.js',
    'packages/dsh-gbridge/skills/grassbag-miniapp-builder/SKILL.md',
    'packages/dsh-gbridge/presets/xiaomajiang/prompt-inject.md',
    'packages/gbridge-client-dart/lib/client.dart',
    'runtime/scripts/build-runtime-bundle.sh',
    'scripts/flutter_version.mjs',
    '.github/workflows/android-release.yml',
  ];
  for (const file of shouldTrigger) {
    assert.equal(isReleaseRelevantFile(file), true, `expected release trigger for ${file}`);
  }

  const shouldSkip = [
    'README.md',
    'CHANGELOG.md',
    'docs/architecture.md',
    'site/index.html',
    'site/assets/app.js',
    '.github/workflows/web-pages.yml',
    '.github/workflows/quality-gate.yml',
    'app/README.md',
    'app/test/widget_test.dart',
    'app/android/app/src/test/BridgeTest.kt',
    'app/apple/tests/IosTests.swift',
    'packages/dsh-gbridge/README.md',
    'packages/dsh-gbridge/docs/notes.md',
    'packages/dsh-gbridge/test/plugin.test.mjs',
    'packages/gbridge-client-dart/test/client_test.dart',
    'scripts/check_release_schedule_gate.test.mjs',
    'runtime/shims/pty.test.mjs',
    'runtime/README.md',
  ];
  for (const file of shouldSkip) {
    assert.equal(isReleaseRelevantFile(file), false, `expected skip for ${file}`);
  }

  assert.equal(hasSkipReleaseDirective('docs: update guide [skip release]'), true);
  assert.equal(hasSkipReleaseDirective('chore: bump [SKIP RELEASE]'), true);
  assert.equal(hasSkipReleaseDirective('feat: add new feature'), false);
});

test('schedule skips when there are zero commits since latest v*.*.* tag', () => {
  const repo = createTempRepo();
  try {
    git(repo, 'tag', 'v2.2.1');
    const result = evaluateReleaseGate({
      cwd: repo,
      eventName: 'schedule',
      ref: 'refs/heads/main',
      headRef: 'HEAD',
    });
    assert.equal(result.shouldRelease, false);
    assert.equal(result.latestTag, 'v2.2.1');
    assert.equal(result.commitCount, 0);
    assert.match(result.summary, /自 v2\.2\.1 以来无新提交/);
  } finally {
    fs.rmSync(repo, { recursive: true, force: true });
  }
});

test('schedule releases when there is a new code commit after latest v*.*.* tag', () => {
  const repo = createTempRepo();
  try {
    git(repo, 'tag', 'v2.2.1');
    writeAndCommit(
      repo,
      { 'app/lib/home_page.dart': 'class HomePage {}\n' },
      'feat(app): add home page',
    );
    const result = evaluateReleaseGate({
      cwd: repo,
      eventName: 'schedule',
      ref: 'refs/heads/main',
      headRef: 'HEAD',
    });
    assert.equal(result.shouldRelease, true);
    assert.equal(result.latestTag, 'v2.2.1');
    assert.equal(result.commitCount, 1);
    assert.deepEqual(result.relevantFiles, ['app/lib/home_page.dart']);
  } finally {
    fs.rmSync(repo, { recursive: true, force: true });
  }
});

test('schedule skips when commits after latest tag only touch docs, tests, or site', () => {
  const repo = createTempRepo();
  try {
    git(repo, 'tag', 'v2.2.1');
    writeAndCommit(repo, { 'docs/guide.md': '# Guide\n' }, 'docs: update guide');
    writeAndCommit(repo, { 'site/index.html': '<h1>Showcase</h1>\n' }, 'feat(site): refresh hero');
    writeAndCommit(
      repo,
      {
        'app/test/home_test.dart': 'void main() {}\n',
        'scripts/example.test.mjs': 'export {};\n',
        'README.md': '# Updated\n',
      },
      'test: add unit tests and readme note',
    );

    const result = evaluateReleaseGate({
      cwd: repo,
      eventName: 'schedule',
      ref: 'refs/heads/main',
      headRef: 'HEAD',
    });
    assert.equal(result.shouldRelease, false);
    assert.equal(result.latestTag, 'v2.2.1');
    assert.equal(result.commitCount, 3);
    assert.deepEqual(result.relevantFiles, []);
  } finally {
    fs.rmSync(repo, { recursive: true, force: true });
  }
});

test('schedule honors [skip release] per commit without masking earlier valid code commits', () => {
  const repo = createTempRepo();
  try {
    git(repo, 'tag', 'v2.2.1');

    // Only a [skip release] code commit + a site commit -> still skip
    writeAndCommit(
      repo,
      { 'app/lib/wip.dart': '// wip\n' },
      'chore: wip experiment [skip release]',
    );
    writeAndCommit(
      repo,
      { 'site/landing.html': '<p>hi</p>\n' },
      'chore(site): update copy',
    );
    const skipped = evaluateReleaseGate({
      cwd: repo,
      eventName: 'schedule',
      ref: 'refs/heads/main',
    });
    assert.equal(skipped.shouldRelease, false);
    assert.equal(skipped.commitCount, 2);
    assert.equal(skipped.skippedByDirectiveCount, 1);

    // Add a real code commit, followed by a [skip release] HEAD commit -> must release!
    writeAndCommit(
      repo,
      { 'packages/dsh-gbridge/lib/bridge.js': 'export const ok = true;\n' },
      'fix(gbridge): harden reconnect',
    );
    writeAndCommit(
      repo,
      { 'docs/release-note.md': 'memo\n' },
      'docs: add memo [skip release]',
    );
    const released = evaluateReleaseGate({
      cwd: repo,
      eventName: 'schedule',
      ref: 'refs/heads/main',
    });
    assert.equal(released.shouldRelease, true);
    assert.equal(released.commitCount, 4);
    assert.equal(released.skippedByDirectiveCount, 2);
    assert.deepEqual(released.relevantFiles, ['packages/dsh-gbridge/lib/bridge.js']);
  } finally {
    fs.rmSync(repo, { recursive: true, force: true });
  }
});

test('workflow_dispatch and explicit v*.*.* tags always force release regardless of commits', () => {
  const repo = createTempRepo();
  try {
    git(repo, 'tag', 'v2.2.1');

    const manual = evaluateReleaseGate({
      cwd: repo,
      eventName: 'workflow_dispatch',
      ref: 'refs/heads/main',
      reason: '重大更新：小程序引擎 v3 紧急发版',
    });
    assert.equal(manual.shouldRelease, true);
    assert.equal(manual.trigger, 'workflow_dispatch');
    assert.match(manual.summary, /重大更新：小程序引擎 v3 紧急发版/);

    const tagPush = evaluateReleaseGate({
      cwd: repo,
      eventName: 'push',
      ref: 'refs/tags/v2.3.0',
    });
    assert.equal(tagPush.shouldRelease, true);
    assert.equal(tagPush.trigger, 'tag');
    assert.equal(tagPush.latestTag, 'v2.3.0');
  } finally {
    fs.rmSync(repo, { recursive: true, force: true });
  }
});

test('schedule allows first release when repository has no historical v*.*.* tags', () => {
  const repo = createTempRepo();
  try {
    git(repo, 'tag', 'runtime-20260401');
    git(repo, 'tag', 'beta-v0.9.0');

    const result = evaluateReleaseGate({
      cwd: repo,
      eventName: 'schedule',
      ref: 'refs/heads/main',
    });
    assert.equal(result.shouldRelease, true);
    assert.equal(result.latestTag, null);
    assert.match(result.summary, /首次发版/);
  } finally {
    fs.rmSync(repo, { recursive: true, force: true });
  }
});

test('CLI writes should_release and metadata cleanly to --github-output', () => {
  const repo = createTempRepo();
  const outputPath = path.join(repo, 'github-output.txt');
  try {
    git(repo, 'tag', 'v2.2.1');
    execFileSync(
      process.execPath,
      [
        SCRIPT_PATH,
        '--cwd',
        repo,
        '--event',
        'schedule',
        '--ref',
        'refs/heads/main',
        '--head',
        'HEAD',
        '--github-output',
        outputPath,
      ],
      { encoding: 'utf8' },
    );

    const content = fs.readFileSync(outputPath, 'utf8');
    assert.match(content, /^should_release=false$/m);
    assert.match(content, /^latest_tag=v2\.2\.1$/m);
    assert.match(content, /^commit_count=0$/m);
  } finally {
    fs.rmSync(repo, { recursive: true, force: true });
  }
});
