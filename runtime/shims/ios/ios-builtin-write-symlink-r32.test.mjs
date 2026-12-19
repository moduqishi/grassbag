import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { executeIosBuiltinArgv, executeIosShellScript } from './ios-builtin-commands.mjs';

function makeSandboxPair(prefix = 'gb-ios-write-symlink-r32-') {
  const base = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), prefix)));
  const sandbox = path.join(base, 'sandbox');
  const outside = path.join(base, 'outside');
  fs.mkdirSync(sandbox, { recursive: true });
  fs.mkdirSync(outside, { recursive: true });
  return {
    base,
    sandbox,
    outside,
    cleanup() {
      fs.rmSync(base, { recursive: true, force: true });
    },
  };
}

test('(a) shell output redirections block dangling/valid outside symlinks while preserving /dev/null and in-sandbox writes', async () => {
  const env = makeSandboxPair();
  try {
    const outsideExisting = path.join(env.outside, 'secret.txt');
    const outsideNew = path.join(env.outside, 'created-by-redir.txt');
    const outsideNewAppend = path.join(env.outside, 'created-by-append.txt');
    const outsideNewErr = path.join(env.outside, 'created-by-err.txt');
    const outsideNewBoth = path.join(env.outside, 'created-by-both.txt');
    const outsideChainNew = path.join(env.outside, 'created-by-chain.txt');
    fs.writeFileSync(outsideExisting, 'untouched', 'utf8');

    fs.symlinkSync(outsideExisting, path.join(env.sandbox, 'valid-out'));
    fs.symlinkSync(outsideNew, path.join(env.sandbox, 'dangling-out'));
    fs.symlinkSync(outsideNewAppend, path.join(env.sandbox, 'dangling-append'));
    fs.symlinkSync(outsideNewErr, path.join(env.sandbox, 'dangling-err'));
    fs.symlinkSync(outsideNewBoth, path.join(env.sandbox, 'dangling-both'));
    fs.symlinkSync(outsideChainNew, path.join(env.sandbox, 'hop2'));
    fs.symlinkSync(path.join(env.sandbox, 'hop2'), path.join(env.sandbox, 'hop1'));
    fs.symlinkSync(path.join(env.outside, 'no-such-dir'), path.join(env.sandbox, 'dangling-dir'));

    // 1. > to dangling outside symlink
    let res = await executeIosShellScript('echo pwn > dangling-out', { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNew), false);

    // 2. > to valid outside symlink
    res = await executeIosShellScript('echo pwn > valid-out', { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideExisting, 'utf8'), 'untouched');

    // 3. >> to dangling outside symlink
    res = await executeIosShellScript('echo pwn >> dangling-append', { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNewAppend), false);

    // 4. 2> and &> to dangling outside symlinks
    res = await executeIosShellScript('cat nonexistent-file 2> dangling-err', { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNewErr), false);

    res = await executeIosShellScript('echo hi &> dangling-both', { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNewBoth), false);

    // 5. Multi-hop symlink chain escaping sandbox
    res = await executeIosShellScript('echo pwn > hop1', { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideChainNew), false);

    // 6. Dangling parent directory symlink pointing outside sandbox
    res = await executeIosShellScript('echo pwn > dangling-dir/file.txt', { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);

    // 7. Regressions: /dev/null, normal file > and >>, and in-sandbox symlink
    res = await executeIosShellScript('echo discard > /dev/null && echo ok > normal.txt && echo more >> normal.txt', {
      cwd: env.sandbox,
    });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.readFileSync(path.join(env.sandbox, 'normal.txt'), 'utf8'), 'ok\nmore\n');

    fs.symlinkSync(path.join(env.sandbox, 'inside-target.txt'), path.join(env.sandbox, 'link-in'));
    res = await executeIosShellScript('echo via-link > link-in', { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.readFileSync(path.join(env.sandbox, 'inside-target.txt'), 'utf8'), 'via-link\n');
  } finally {
    env.cleanup();
  }
});

test('(b) touch blocks dangling/valid outside symlinks while preserving normal in-sandbox touch', async () => {
  const env = makeSandboxPair();
  try {
    const outsideExisting = path.join(env.outside, 'existing.txt');
    const outsideNew = path.join(env.outside, 'touch-created.txt');
    fs.writeFileSync(outsideExisting, 'keep', 'utf8');
    const oldTime = new Date(Date.now() - 60_000);
    fs.utimesSync(outsideExisting, oldTime, oldTime);
    const beforeMtime = fs.statSync(outsideExisting).mtimeMs;

    fs.symlinkSync(outsideNew, path.join(env.sandbox, 'dangling-touch'));
    fs.symlinkSync(outsideExisting, path.join(env.sandbox, 'valid-touch'));

    // 1. Dangling outside symlink must not create outside file
    let res = await executeIosBuiltinArgv(['touch', 'dangling-touch'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNew), false);

    // 2. Valid outside symlink must not update mtime
    res = await executeIosBuiltinArgv(['touch', 'valid-touch'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.statSync(outsideExisting).mtimeMs, beforeMtime);

    // 3. touch -c on valid outside symlink is also blocked
    res = await executeIosBuiltinArgv(['touch', '-c', 'valid-touch'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);

    // 4. Normal touch in sandbox and through in-sandbox symlink succeeds
    res = await executeIosBuiltinArgv(['touch', 'fresh.txt'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.existsSync(path.join(env.sandbox, 'fresh.txt')), true);

    fs.symlinkSync(path.join(env.sandbox, 'via-touch.txt'), path.join(env.sandbox, 'link-touch-in'));
    res = await executeIosBuiltinArgv(['touch', 'link-touch-in'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.existsSync(path.join(env.sandbox, 'via-touch.txt')), true);
  } finally {
    env.cleanup();
  }
});

test('(c) mkdir and mkdir -p validate every ancestor and target segment against outside/dangling symlinks', async () => {
  const env = makeSandboxPair();
  try {
    const outsideNewDir = path.join(env.outside, 'mkdir-escape');
    const outsideNestedDir = path.join(env.outside, 'mkdir-nested-escape');
    const outsideExistingDir = path.join(env.outside, 'existing-dir');
    fs.mkdirSync(outsideExistingDir, { recursive: true });

    fs.symlinkSync(outsideNewDir, path.join(env.sandbox, 'dangling-dir-link'));
    fs.symlinkSync(outsideExistingDir, path.join(env.sandbox, 'valid-dir-link'));
    fs.mkdirSync(path.join(env.sandbox, 'real-parent'), { recursive: true });
    fs.symlinkSync(outsideNestedDir, path.join(env.sandbox, 'real-parent', 'dangling-mid'));
    fs.symlinkSync(path.join('..', 'outside', 'rel-escape'), path.join(env.sandbox, 'rel-dangling'));

    // 1. Direct dangling outside symlink (both mkdir and mkdir -p)
    let res = await executeIosBuiltinArgv(['mkdir', 'dangling-dir-link'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNewDir), false);

    res = await executeIosBuiltinArgv(['mkdir', '-p', 'dangling-dir-link/sub/leaf'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNewDir), false);

    // 2. Intermediate dangling symlink inside an existing sandbox directory
    res = await executeIosBuiltinArgv(['mkdir', '-p', 'real-parent/dangling-mid/child'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNestedDir), false);

    // 3. Valid outside symlink as ancestor
    res = await executeIosBuiltinArgv(['mkdir', '-p', 'valid-dir-link/pwned'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(path.join(outsideExistingDir, 'pwned')), false);

    // 4. Relative dangling symlink escaping sandbox
    res = await executeIosBuiltinArgv(['mkdir', '-p', 'rel-dangling/sub'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(path.join(env.outside, 'rel-escape')), false);

    // 5. Normal mkdir, mkdir -p, mkdir -p ., and in-sandbox symlink ancestor succeed
    res = await executeIosBuiltinArgv(['mkdir', '-p', 'a/b/c'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.statSync(path.join(env.sandbox, 'a', 'b', 'c')).isDirectory(), true);

    res = await executeIosBuiltinArgv(['mkdir', '-p', '.'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));

    fs.symlinkSync(path.join(env.sandbox, 'a'), path.join(env.sandbox, 'link-to-a'));
    res = await executeIosBuiltinArgv(['mkdir', '-p', 'link-to-a/via-link/sub'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.statSync(path.join(env.sandbox, 'a', 'via-link', 'sub')).isDirectory(), true);
  } finally {
    env.cleanup();
  }
});

test('(d) tee and tee -a block dangling/valid outside symlinks while preserving /dev/null and normal writes', async () => {
  const env = makeSandboxPair();
  try {
    const outsideExisting = path.join(env.outside, 'tee-secret.txt');
    const outsideNew = path.join(env.outside, 'tee-created.txt');
    fs.writeFileSync(outsideExisting, 'safe', 'utf8');

    fs.symlinkSync(outsideNew, path.join(env.sandbox, 'dangling-tee'));
    fs.symlinkSync(outsideExisting, path.join(env.sandbox, 'valid-tee'));

    // 1. tee to dangling outside symlink
    let res = await executeIosShellScript('echo payload | tee dangling-tee', { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNew), false);

    // 2. tee -a to valid outside symlink
    res = await executeIosShellScript('echo payload | tee -a valid-tee', { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideExisting, 'utf8'), 'safe');

    // 3. Regressions: tee /dev/null, tee normal, tee -a normal, and in-sandbox symlink
    res = await executeIosShellScript('echo line1 | tee /dev/null out.txt && echo line2 | tee -a out.txt', {
      cwd: env.sandbox,
    });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.readFileSync(path.join(env.sandbox, 'out.txt'), 'utf8'), 'line1\nline2\n');

    fs.symlinkSync(path.join(env.sandbox, 'tee-in.txt'), path.join(env.sandbox, 'link-tee-in'));
    res = await executeIosShellScript('echo ok | tee link-tee-in', { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.readFileSync(path.join(env.sandbox, 'tee-in.txt'), 'utf8'), 'ok\n');
  } finally {
    env.cleanup();
  }
});

test('(e) chmod blocks valid/dangling outside symlinks while preserving in-sandbox chmod', async () => {
  const env = makeSandboxPair();
  try {
    const outsideFile = path.join(env.outside, 'chmod-victim.txt');
    const outsideDangling = path.join(env.outside, 'chmod-missing.txt');
    fs.writeFileSync(outsideFile, 'secret', 'utf8');
    fs.chmodSync(outsideFile, 0o600);

    fs.symlinkSync(outsideFile, path.join(env.sandbox, 'valid-chmod'));
    fs.symlinkSync(outsideDangling, path.join(env.sandbox, 'dangling-chmod'));
    fs.symlinkSync(env.outside, path.join(env.sandbox, 'parent-escape'));

    // 1. Octal chmod on valid outside symlink
    let res = await executeIosBuiltinArgv(['chmod', '777', 'valid-chmod'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.statSync(outsideFile).mode & 0o777, 0o600);

    // 2. Symbolic chmod on valid outside symlink
    res = await executeIosBuiltinArgv(['chmod', '+x', 'valid-chmod'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.statSync(outsideFile).mode & 0o777, 0o600);

    // 3. chmod on dangling outside symlink
    res = await executeIosBuiltinArgv(['chmod', '644', 'dangling-chmod'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);

    // 4. chmod through escaping parent directory symlink
    res = await executeIosBuiltinArgv(['chmod', '777', 'parent-escape/chmod-victim.txt'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.statSync(outsideFile).mode & 0o777, 0o600);

    // 5. Normal chmod (octal & symbolic) and chmod via in-sandbox symlink succeed
    const insideFile = path.join(env.sandbox, 'script.sh');
    fs.writeFileSync(insideFile, '#!/bin/sh\n', 'utf8');
    fs.chmodSync(insideFile, 0o644);
    fs.symlinkSync(insideFile, path.join(env.sandbox, 'link-script'));

    res = await executeIosBuiltinArgv(['chmod', '755', 'script.sh'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.statSync(insideFile).mode & 0o777, 0o755);

    res = await executeIosBuiltinArgv(['chmod', 'u-x', 'link-script'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.statSync(insideFile).mode & 0o777, 0o655);
  } finally {
    env.cleanup();
  }
});

test('(f) sed -i blocks valid/dangling outside symlinks while preserving in-sandbox in-place editing', async () => {
  const env = makeSandboxPair();
  try {
    const outsideFile = path.join(env.outside, 'sed-victim.txt');
    const outsideDangling = path.join(env.outside, 'sed-missing.txt');
    fs.writeFileSync(outsideFile, 'hello world\n', 'utf8');

    fs.symlinkSync(outsideFile, path.join(env.sandbox, 'valid-sed'));
    fs.symlinkSync(outsideDangling, path.join(env.sandbox, 'dangling-sed'));

    // 1. sed -i on valid outside symlink
    let res = await executeIosBuiltinArgv(['sed', '-i', 's/world/pwned/g', 'valid-sed'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideFile, 'utf8'), 'hello world\n');

    // 2. sed -i on dangling outside symlink
    res = await executeIosBuiltinArgv(['sed', '-i', 's/a/b/g', 'dangling-sed'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideDangling), false);

    // 3. Normal sed -i and via in-sandbox symlink succeed
    const insideFile = path.join(env.sandbox, 'note.txt');
    fs.writeFileSync(insideFile, 'foo bar\n', 'utf8');
    fs.symlinkSync(insideFile, path.join(env.sandbox, 'link-note'));

    res = await executeIosBuiltinArgv(['sed', '-i', 's/foo/baz/g', 'note.txt'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.readFileSync(insideFile, 'utf8'), 'baz bar\n');

    res = await executeIosBuiltinArgv(['sed', '-i', 's/bar/qux/g', 'link-note'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.readFileSync(insideFile, 'utf8'), 'baz qux\n');
  } finally {
    env.cleanup();
  }
});

test('(g) tar -cf and -xf block outside/dangling symlinks on archive output and extraction paths', async () => {
  const env = makeSandboxPair();
  try {
    const outsideExisting = path.join(env.outside, 'tar-victim.txt');
    const outsideArchiveNew = path.join(env.outside, 'tar-created.tar');
    const outsideExtractNew = path.join(env.outside, 'tar-extracted.txt');
    const outsideExtractDirNew = path.join(env.outside, 'tar-extracted-dir');
    fs.writeFileSync(outsideExisting, 'keep-outside', 'utf8');

    // Prepare source files inside sandbox
    fs.mkdirSync(path.join(env.sandbox, 'src', 'sub'), { recursive: true });
    fs.writeFileSync(path.join(env.sandbox, 'src', 'sub', 'payload.txt'), 'tar-payload', 'utf8');

    // 1. tar -cf to dangling outside symlink
    fs.symlinkSync(outsideArchiveNew, path.join(env.sandbox, 'dangling.tar'));
    let res = await executeIosBuiltinArgv(['tar', '-cf', 'dangling.tar', 'src'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideArchiveNew), false);

    // 2. tar -czf to valid outside symlink
    fs.symlinkSync(outsideExisting, path.join(env.sandbox, 'valid.tar.gz'));
    res = await executeIosBuiltinArgv(['tar', '-czf', 'valid.tar.gz', 'src'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideExisting, 'utf8'), 'keep-outside');

    // 3. Create a valid archive inside sandbox
    res = await executeIosBuiltinArgv(['tar', '-czf', 'good.tar.gz', 'src'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));

    // 4. tar -xzf into directory with pre-planted dangling file symlink pointing outside
    const extract1 = path.join(env.sandbox, 'extract1');
    fs.mkdirSync(path.join(extract1, 'src', 'sub'), { recursive: true });
    fs.symlinkSync(outsideExtractNew, path.join(extract1, 'src', 'sub', 'payload.txt'));
    res = await executeIosBuiltinArgv(['tar', '-xzf', 'good.tar.gz', '-C', 'extract1'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideExtractNew), false);

    // 5. tar -xzf into directory with pre-planted valid file symlink pointing outside
    const extract2 = path.join(env.sandbox, 'extract2');
    fs.mkdirSync(path.join(extract2, 'src', 'sub'), { recursive: true });
    fs.symlinkSync(outsideExisting, path.join(extract2, 'src', 'sub', 'payload.txt'));
    res = await executeIosBuiltinArgv(['tar', '-xzf', 'good.tar.gz', '-C', 'extract2'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideExisting, 'utf8'), 'keep-outside');

    // 6. tar -xzf into directory with pre-planted dangling directory symlink pointing outside
    const extract3 = path.join(env.sandbox, 'extract3');
    fs.mkdirSync(path.join(extract3, 'src'), { recursive: true });
    fs.symlinkSync(outsideExtractDirNew, path.join(extract3, 'src', 'sub'));
    res = await executeIosBuiltinArgv(['tar', '-xzf', 'good.tar.gz', '-C', 'extract3'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideExtractDirNew), false);

    // 7. tar -xzf into directory with pre-planted valid directory symlink pointing outside
    const extract4 = path.join(env.sandbox, 'extract4');
    fs.mkdirSync(path.join(extract4, 'src'), { recursive: true });
    fs.symlinkSync(env.outside, path.join(extract4, 'src', 'sub'));
    res = await executeIosBuiltinArgv(['tar', '-xzf', 'good.tar.gz', '-C', 'extract4'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(path.join(env.outside, 'payload.txt')), false);

    // 8. Normal tar -xzf extraction into clean directory succeeds
    const extractOk = path.join(env.sandbox, 'extract-ok');
    fs.mkdirSync(extractOk, { recursive: true });
    res = await executeIosBuiltinArgv(['tar', '-xzf', 'good.tar.gz', '-C', 'extract-ok'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.readFileSync(path.join(extractOk, 'src', 'sub', 'payload.txt'), 'utf8'), 'tar-payload');
  } finally {
    env.cleanup();
  }
});

test('(h) curl -o blocks dangling/valid outside symlinks while preserving /dev/null and normal downloads', async () => {
  const env = makeSandboxPair();
  try {
    const outsideExisting = path.join(env.outside, 'curl-victim.txt');
    const outsideNew = path.join(env.outside, 'curl-created.txt');
    fs.writeFileSync(outsideExisting, 'untouched-curl', 'utf8');

    fs.symlinkSync(outsideNew, path.join(env.sandbox, 'dangling-curl'));
    fs.symlinkSync(outsideExisting, path.join(env.sandbox, 'valid-curl'));

    let fetchCount = 0;
    const mockFetch = async () => {
      fetchCount += 1;
      return new Response('downloaded-body', { status: 200, statusText: 'OK' });
    };

    // 1. curl -o to dangling outside symlink is blocked before writing (and before fetch)
    let res = await executeIosBuiltinArgv(['curl', '-o', 'dangling-curl', 'https://example.com/file'], {
      cwd: env.sandbox,
      curlFetch: mockFetch,
    });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNew), false);
    assert.equal(fetchCount, 0);

    // 2. curl -o to valid outside symlink is blocked
    res = await executeIosBuiltinArgv(['curl', '-o', 'valid-curl', 'https://example.com/file'], {
      cwd: env.sandbox,
      curlFetch: mockFetch,
    });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideExisting, 'utf8'), 'untouched-curl');
    assert.equal(fetchCount, 0);

    // 3. curl -o /dev/null succeeds
    res = await executeIosBuiltinArgv(['curl', '-o', '/dev/null', '-w', '%{http_code}', 'https://example.com/file'], {
      cwd: env.sandbox,
      curlFetch: mockFetch,
    });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(res.stdout.toString('utf8'), '200');
    assert.equal(fetchCount, 1);

    // 4. curl -o to normal in-sandbox file and in-sandbox symlink succeeds
    res = await executeIosBuiltinArgv(['curl', '-o', 'saved.txt', 'https://example.com/file'], {
      cwd: env.sandbox,
      curlFetch: mockFetch,
    });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.readFileSync(path.join(env.sandbox, 'saved.txt'), 'utf8'), 'downloaded-body');

    fs.symlinkSync(path.join(env.sandbox, 'via-curl.txt'), path.join(env.sandbox, 'link-curl-in'));
    res = await executeIosBuiltinArgv(['curl', '-o', 'link-curl-in', 'https://example.com/file'], {
      cwd: env.sandbox,
      curlFetch: mockFetch,
    });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.readFileSync(path.join(env.sandbox, 'via-curl.txt'), 'utf8'), 'downloaded-body');
  } finally {
    env.cleanup();
  }
});
