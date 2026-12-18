import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

import { parseVersionLine } from './flutter_version.mjs';

function parseArgs(argv) {
  const options = {};
  for (let index = 0; index < argv.length; index += 1) {
    const token = argv[index];
    if (!token.startsWith('--')) continue;
    const key = token.slice(2);
    const next = argv[index + 1];
    if (!next || next.startsWith('--')) {
      options[key] = 'true';
      continue;
    }
    options[key] = next;
    index += 1;
  }
  return options;
}

function runGit(args, options = {}) {
  const output = execFileSync('git', args, {
    encoding: 'utf8',
    stdio: options.stdio ?? 'pipe',
    cwd: options.cwd,
  });
  return typeof output === 'string' ? output.trim() : '';
}

export function resolveSafeTargetPath(worktreeDir, targetFile) {
  if (typeof targetFile !== 'string' || targetFile.trim().length === 0) {
    throw new Error('Target file path must be a non-empty relative path.');
  }
  if (path.isAbsolute(targetFile)) {
    throw new Error(`Target file path must be relative to worktree root: ${targetFile}`);
  }
  const resolvedRoot = path.resolve(worktreeDir);
  const resolvedTarget = path.resolve(resolvedRoot, targetFile);
  const rel = path.relative(resolvedRoot, resolvedTarget);
  const relPosix = rel.split(path.sep).join('/');
  if (
    !rel ||
    rel === '.' ||
    rel === '..' ||
    rel.startsWith(`..${path.sep}`) ||
    path.isAbsolute(rel) ||
    relPosix === '.git' ||
    relPosix.startsWith('.git/')
  ) {
    throw new Error(`Target file path escapes worktree root: ${targetFile}`);
  }
  return { targetPath: resolvedTarget, relativeTarget: relPosix };
}

export function syncReleaseVersionBranch({
  cwd,
  branch = 'release-version',
  sourceFile = 'app/pubspec.yaml',
  targetFile,
  message = 'chore: sync release version state',
} = {}) {
  const repoRoot = runGit(['rev-parse', '--show-toplevel'], { cwd });
  const sourcePath = path.resolve(repoRoot, sourceFile);
  const relSource = path.relative(repoRoot, sourcePath);
  const defaultTargetFile =
    !relSource.startsWith('..') && !path.isAbsolute(relSource) ? relSource : 'app/pubspec.yaml';
  const effectiveTargetFile = targetFile ?? defaultTargetFile;

  if (!fs.existsSync(sourcePath)) {
    throw new Error(`Source file not found: ${sourcePath}`);
  }

  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'grassbag-release-version-'));
  let tempOrphanBranch = null;
  const cleanup = () => {
    try {
      runGit(['worktree', 'remove', '--force', tempDir], { cwd: repoRoot, stdio: 'ignore' });
    } catch {
      // ignore cleanup failures
    }
    if (tempOrphanBranch) {
      try {
        runGit(['update-ref', '-d', `refs/heads/${tempOrphanBranch}`], {
          cwd: repoRoot,
          stdio: 'ignore',
        });
      } catch {
        // ignore cleanup failures
      }
    }
    try {
      fs.rmSync(tempDir, { recursive: true, force: true });
    } catch {
      // ignore
    }
  };

  try {
    const { targetPath, relativeTarget } = resolveSafeTargetPath(tempDir, effectiveTargetFile);

    try {
      runGit(['fetch', 'origin', `${branch}:refs/remotes/origin/${branch}`], {
        cwd: repoRoot,
        stdio: 'ignore',
      });
    } catch {
      // branch might not exist yet
    }

    let hasRemoteBranch = true;
    try {
      runGit(['show-ref', '--verify', '--quiet', `refs/remotes/origin/${branch}`], {
        cwd: repoRoot,
        stdio: 'ignore',
      });
    } catch {
      hasRemoteBranch = false;
    }

    if (hasRemoteBranch) {
      // Stay on detached HEAD so we never fail when `branch` is checked out in another worktree.
      runGit(['worktree', 'add', '--detach', tempDir, `refs/remotes/origin/${branch}`], {
        cwd: repoRoot,
        stdio: 'ignore',
      });
    } else {
      runGit(['worktree', 'add', '--detach', tempDir, 'HEAD'], {
        cwd: repoRoot,
        stdio: 'ignore',
      });
      tempOrphanBranch = `grassbag-sync-orphan-${process.pid}-${Date.now()}`;
      runGit(['checkout', '--orphan', tempOrphanBranch], { cwd: tempDir, stdio: 'ignore' });
      try {
        runGit(['rm', '-rf', '.'], { cwd: tempDir, stdio: 'ignore' });
      } catch {
        // ignore empty tree cleanup failures
      }
    }

    const nextVersion = parseVersionLine(fs.readFileSync(sourcePath, 'utf8'));
    if (fs.existsSync(targetPath)) {
      const existingVersion = parseVersionLine(fs.readFileSync(targetPath, 'utf8'));
      if (nextVersion.build < existingVersion.build) {
        throw new Error(
          `Refusing to regress ${branch} build number from ${existingVersion.build} to ${nextVersion.build}.`,
        );
      }
    }
    fs.mkdirSync(path.dirname(targetPath), { recursive: true });
    fs.copyFileSync(sourcePath, targetPath);

    const readmePath = path.resolve(tempDir, 'README.md');
    if (!fs.existsSync(readmePath)) {
      fs.writeFileSync(
        readmePath,
        [
          '# GrassBag Release Version State',
          '',
          'This orphan branch stores the authoritative `app/pubspec.yaml` version baseline used by',
          'GitHub Actions to auto-increment `versionName` and Android `versionCode` without polluting `main`.',
          '',
        ].join('\n'),
        'utf8',
      );
    }

    runGit(['add', '--', relativeTarget, 'README.md'], { cwd: tempDir, stdio: 'ignore' });

    let hasChanges = true;
    try {
      runGit(['diff', '--cached', '--quiet'], { cwd: tempDir, stdio: 'ignore' });
      hasChanges = false;
    } catch {
      hasChanges = true;
    }

    if (!hasChanges) {
      return { changed: false, branch, targetFile: relativeTarget };
    }

    runGit(
      [
        '-c',
        'user.name=github-actions[bot]',
        '-c',
        'user.email=41898282+github-actions[bot]@users.noreply.github.com',
        'commit',
        '-m',
        message,
      ],
      { cwd: tempDir, stdio: 'ignore' },
    );
    runGit(['push', 'origin', `HEAD:refs/heads/${branch}`], { cwd: tempDir, stdio: 'ignore' });
    return { changed: true, branch, targetFile: relativeTarget };
  } finally {
    cleanup();
  }
}

function main() {
  const options = parseArgs(process.argv.slice(2));
  const result = syncReleaseVersionBranch({
    branch: options.branch ?? 'release-version',
    sourceFile: options['source-file'] ?? 'app/pubspec.yaml',
    targetFile: options['target-file'],
    message: options.message ?? 'chore: sync release version state',
  });
  if (!result.changed) {
    process.stdout.write(`No version state changes for ${result.branch}.\n`);
    return;
  }
  process.stdout.write(`Synced ${result.targetFile} to ${result.branch}.\n`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    main();
  } catch (error) {
    process.stderr.write(`${error instanceof Error ? error.message : `${error}`}\n`);
    process.exitCode = 1;
  }
}
