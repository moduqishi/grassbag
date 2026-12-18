import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import {
  resolveSafeTargetPath,
  syncReleaseVersionBranch,
} from './sync_release_version_branch.mjs';

function git(cwd, ...args) {
  return execFileSync('git', args, { cwd, encoding: 'utf8' }).trim();
}

test('resolveSafeTargetPath rejects path traversal, absolute paths, and .git targets', () => {
  const root = path.join(os.tmpdir(), 'gb-sync-target-root');

  const ok = resolveSafeTargetPath(root, 'app/pubspec.yaml');
  assert.equal(ok.targetPath, path.resolve(root, 'app/pubspec.yaml'));
  assert.equal(ok.relativeTarget, 'app/pubspec.yaml');

  for (const bad of [
    '',
    '   ',
    '.',
    '..',
    '../outside.yaml',
    'app/../../outside.yaml',
    '/etc/passwd',
    '.git',
    '.git/config',
  ]) {
    assert.throws(
      () => resolveSafeTargetPath(root, bad),
      /Target file path/,
      `expected rejection for targetFile=${JSON.stringify(bad)}`,
    );
  }
});

test('syncReleaseVersionBranch uses detached HEAD, preserves main .git/config, and works when target branch is checked out elsewhere', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-sync-branch-test-'));
  const bareRemote = path.join(tmp, 'remote.git');
  const mainRepo = path.join(tmp, 'main-repo');
  const otherWorktree = path.join(tmp, 'checked-out-release-version');

  try {
    fs.mkdirSync(bareRemote, { recursive: true });
    git(bareRemote, 'init', '--bare');

    fs.mkdirSync(mainRepo, { recursive: true });
    git(mainRepo, 'init', '-b', 'main');
    git(mainRepo, 'config', 'user.name', 'Original Developer');
    git(mainRepo, 'config', 'user.email', 'dev@example.com');
    git(mainRepo, 'remote', 'add', 'origin', bareRemote);

    fs.mkdirSync(path.join(mainRepo, 'app'), { recursive: true });
    fs.writeFileSync(
      path.join(mainRepo, 'app', 'pubspec.yaml'),
      'name: grassbag\nversion: 1.0.0+10\n',
      'utf8',
    );
    git(mainRepo, 'add', 'app/pubspec.yaml');
    git(mainRepo, 'commit', '-m', 'init main');
    git(mainRepo, 'push', '-u', 'origin', 'main');

    const configBefore = fs.readFileSync(path.join(mainRepo, '.git', 'config'), 'utf8');

    // 1. Initial sync creates orphan `release-version` on remote
    const first = syncReleaseVersionBranch({
      cwd: mainRepo,
      branch: 'release-version',
      sourceFile: 'app/pubspec.yaml',
      message: 'chore: seed release-version 1.0.0+10',
    });
    assert.equal(first.changed, true);
    assert.equal(git(mainRepo, 'config', '--local', 'user.name'), 'Original Developer');
    assert.equal(git(mainRepo, 'config', '--local', 'user.email'), 'dev@example.com');
    assert.equal(fs.readFileSync(path.join(mainRepo, '.git', 'config'), 'utf8'), configBefore);
    // Ensure no temporary orphan branch leaked in main repo
    const localBranchesAfterFirst = git(mainRepo, 'branch', '--format=%(refname:short)').split('\n');
    assert.deepEqual(localBranchesAfterFirst, ['main']);

    // 2. Check out `release-version` in another linked worktree to reproduce checkout -B conflict
    git(mainRepo, 'fetch', 'origin', 'release-version:refs/remotes/origin/release-version');
    git(mainRepo, 'worktree', 'add', '-b', 'release-version', otherWorktree, 'refs/remotes/origin/release-version');

    // Update pubspec version and sync again while `release-version` is checked out in `otherWorktree`
    fs.writeFileSync(
      path.join(mainRepo, 'app', 'pubspec.yaml'),
      'name: grassbag\nversion: 1.0.1+11\n',
      'utf8',
    );
    const second = syncReleaseVersionBranch({
      cwd: mainRepo,
      branch: 'release-version',
      sourceFile: 'app/pubspec.yaml',
      message: 'chore: bump release-version 1.0.1+11',
    });
    assert.equal(second.changed, true);

    // Verify remote branch received the commit authored by github-actions[bot]
    const remotePubspec = git(bareRemote, 'show', 'refs/heads/release-version:app/pubspec.yaml');
    assert.match(remotePubspec, /version: 1\.0\.1\+11/);
    const authorName = git(bareRemote, 'log', '-1', '--format=%an', 'refs/heads/release-version');
    assert.equal(authorName, 'github-actions[bot]');

    // Main repo .git/config must remain untouched (no user.name/email overwrite)
    assert.equal(git(mainRepo, 'config', '--local', 'user.name'), 'Original Developer');
    assert.equal(git(mainRepo, 'config', '--local', 'user.email'), 'dev@example.com');

    // 3. Reject regressing build number
    fs.writeFileSync(
      path.join(mainRepo, 'app', 'pubspec.yaml'),
      'name: grassbag\nversion: 1.0.0+9\n',
      'utf8',
    );
    assert.throws(
      () =>
        syncReleaseVersionBranch({
          cwd: mainRepo,
          branch: 'release-version',
          sourceFile: 'app/pubspec.yaml',
        }),
      /Refusing to regress release-version build number from 11 to 9/,
    );

    // 4. Reject escaping --target-file
    assert.throws(
      () =>
        syncReleaseVersionBranch({
          cwd: mainRepo,
          branch: 'release-version',
          sourceFile: 'app/pubspec.yaml',
          targetFile: '../escaped.yaml',
        }),
      /escapes worktree root/,
    );
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
