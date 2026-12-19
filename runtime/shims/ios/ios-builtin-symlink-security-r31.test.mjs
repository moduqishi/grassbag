import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import { executeIosBuiltinArgv, executeIosShellScript } from './ios-builtin-commands.mjs';

function makeSandboxPair(prefix = 'gb-ios-symlink-r31-') {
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

test('rm and rm -rf unlink symlinks themselves without deleting target files or outside directories', async () => {
  const env = makeSandboxPair();
  try {
    const insideFile = path.join(env.sandbox, 'inside.txt');
    const insideDir = path.join(env.sandbox, 'inside-dir');
    const insideDirChild = path.join(insideDir, 'keep.txt');
    const outsideFile = path.join(env.outside, 'secret.txt');
    const outsideDir = path.join(env.outside, 'secret-dir');
    const outsideDirChild = path.join(outsideDir, 'precious.txt');

    fs.writeFileSync(insideFile, 'inside-data', 'utf8');
    fs.mkdirSync(insideDir, { recursive: true });
    fs.writeFileSync(insideDirChild, 'inside-dir-data', 'utf8');
    fs.writeFileSync(outsideFile, 'outside-secret', 'utf8');
    fs.mkdirSync(outsideDir, { recursive: true });
    fs.writeFileSync(outsideDirChild, 'outside-dir-secret', 'utf8');

    const linkInsideFile = path.join(env.sandbox, 'link-inside-file');
    const linkInsideDir = path.join(env.sandbox, 'link-inside-dir');
    const linkOutsideFile = path.join(env.sandbox, 'link-outside-file');
    const linkOutsideDir = path.join(env.sandbox, 'link-outside-dir');
    const linkOutsideDirSlash = path.join(env.sandbox, 'link-outside-dir-slash');
    const danglingInside = path.join(env.sandbox, 'dangling-inside');
    const danglingOutside = path.join(env.sandbox, 'dangling-outside');
    const parentEscapeLink = path.join(env.sandbox, 'parent-escape');

    fs.symlinkSync(insideFile, linkInsideFile);
    fs.symlinkSync(insideDir, linkInsideDir);
    fs.symlinkSync(outsideFile, linkOutsideFile);
    fs.symlinkSync(outsideDir, linkOutsideDir);
    fs.symlinkSync(outsideDir, linkOutsideDirSlash);
    fs.symlinkSync(path.join(env.sandbox, 'does-not-exist'), danglingInside);
    fs.symlinkSync(path.join(env.outside, 'does-not-exist'), danglingOutside);
    fs.symlinkSync(env.outside, parentEscapeLink);

    // 1. rm on symlink to in-sandbox file only deletes the symlink, not the target
    let res = await executeIosBuiltinArgv(['rm', 'link-inside-file'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.throws(() => fs.lstatSync(linkInsideFile), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(insideFile, 'utf8'), 'inside-data');

    // 2. rm -rf on symlink to in-sandbox dir only deletes the symlink, not the target dir
    res = await executeIosBuiltinArgv(['rm', '-rf', 'link-inside-dir'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.throws(() => fs.lstatSync(linkInsideDir), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(insideDirChild, 'utf8'), 'inside-dir-data');

    // 3. rm on symlink to outside file deletes symlink only, outside file stays intact
    res = await executeIosBuiltinArgv(['rm', 'link-outside-file'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.throws(() => fs.lstatSync(linkOutsideFile), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(outsideFile, 'utf8'), 'outside-secret');

    // 4. rm -rf on symlink to outside dir (with and without trailing slash) deletes symlink only
    res = await executeIosBuiltinArgv(['rm', '-rf', 'link-outside-dir', 'link-outside-dir-slash/'], {
      cwd: env.sandbox,
    });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.throws(() => fs.lstatSync(linkOutsideDir), { code: 'ENOENT' });
    assert.throws(() => fs.lstatSync(linkOutsideDirSlash), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(outsideDirChild, 'utf8'), 'outside-dir-secret');

    // 5. rm and rm -f on dangling symlinks (inside and outside) delete the links themselves
    res = await executeIosBuiltinArgv(['rm', 'dangling-inside'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.throws(() => fs.lstatSync(danglingInside), { code: 'ENOENT' });

    res = await executeIosBuiltinArgv(['rm', '-f', 'dangling-outside'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.throws(() => fs.lstatSync(danglingOutside), { code: 'ENOENT' });

    // 6. rm through a symlinked parent directory pointing outside sandbox is blocked
    res = await executeIosBuiltinArgv(['rm', 'parent-escape/secret.txt'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideFile, 'utf8'), 'outside-secret');

    // 7. rm -rf on a real directory containing a symlink to outside dir must not clear outside dir
    const container = path.join(env.sandbox, 'container');
    fs.mkdirSync(container);
    fs.symlinkSync(outsideDir, path.join(container, 'nested-outside-link'));
    res = await executeIosBuiltinArgv(['rm', '-rf', 'container'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.existsSync(container), false);
    assert.equal(fs.readFileSync(outsideDirChild, 'utf8'), 'outside-dir-secret');

    // 8. Protected root guard remains enforced
    res = await executeIosBuiltinArgv(['rm', '-rf', env.sandbox], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /refusing to remove protected root/);
    assert.equal(fs.existsSync(env.sandbox), true);
  } finally {
    env.cleanup();
  }
});

test('mv moves symlinks themselves and blocks overwriting outside-pointing symlinks or protected roots', async () => {
  const env = makeSandboxPair();
  try {
    const insideFile = path.join(env.sandbox, 'orig.txt');
    const outsideFile = path.join(env.outside, 'victim.txt');
    const outsideNew = path.join(env.outside, 'should-not-exist.txt');
    fs.writeFileSync(insideFile, 'orig-content', 'utf8');
    fs.writeFileSync(outsideFile, 'untouched-outside', 'utf8');

    const linkToInside = path.join(env.sandbox, 'link-orig');
    const linkToOutside = path.join(env.sandbox, 'link-outside');
    const parentEscape = path.join(env.sandbox, 'parent-escape');
    fs.symlinkSync(insideFile, linkToInside);
    fs.symlinkSync(outsideFile, linkToOutside);
    fs.symlinkSync(env.outside, parentEscape);

    // 1. mv moves the symlink itself, leaving target file at original path
    let res = await executeIosBuiltinArgv(['mv', 'link-orig', 'link-orig-renamed'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.readFileSync(insideFile, 'utf8'), 'orig-content');
    assert.equal(fs.lstatSync(path.join(env.sandbox, 'link-orig-renamed')).isSymbolicLink(), true);
    assert.throws(() => fs.lstatSync(linkToInside), { code: 'ENOENT' });

    // 2. mv on symlink pointing outside sandbox moves only the symlink, outside file untouched
    res = await executeIosBuiltinArgv(['mv', 'link-outside', 'link-outside-renamed'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.lstatSync(path.join(env.sandbox, 'link-outside-renamed')).isSymbolicLink(), true);
    assert.equal(fs.readFileSync(outsideFile, 'utf8'), 'untouched-outside');

    // 3. mv through symlinked parent dir pointing outside is blocked
    res = await executeIosBuiltinArgv(['mv', 'parent-escape/victim.txt', 'stolen.txt'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideFile, 'utf8'), 'untouched-outside');

    // 4. mv into destIsDir where dest/basename is a symlink pointing outside (existing or dangling) is blocked
    const destDir = path.join(env.sandbox, 'dest');
    fs.mkdirSync(destDir);
    fs.writeFileSync(path.join(env.sandbox, 'payload.txt'), 'pwn', 'utf8');
    fs.symlinkSync(outsideFile, path.join(destDir, 'payload.txt'));

    res = await executeIosBuiltinArgv(['mv', 'payload.txt', 'dest'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideFile, 'utf8'), 'untouched-outside');
    assert.equal(fs.existsSync(path.join(env.sandbox, 'payload.txt')), true);

    fs.writeFileSync(path.join(env.sandbox, 'dangling-payload.txt'), 'pwn2', 'utf8');
    fs.symlinkSync(outsideNew, path.join(destDir, 'dangling-payload.txt'));
    res = await executeIosBuiltinArgv(['mv', 'dangling-payload.txt', 'dest'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNew), false);

    // 5. mv to direct destination that is a dangling symlink pointing outside is blocked
    const directDangling = path.join(env.sandbox, 'direct-dangling');
    fs.symlinkSync(outsideNew, directDangling);
    res = await executeIosBuiltinArgv(['mv', 'payload.txt', 'direct-dangling'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNew), false);

    // 6. mv into destIsDir where dest/basename is a symlink pointing to protected root is blocked
    fs.writeFileSync(path.join(env.sandbox, 'root-clash.txt'), 'x', 'utf8');
    fs.symlinkSync(env.sandbox, path.join(destDir, 'root-clash.txt'));
    res = await executeIosBuiltinArgv(['mv', 'root-clash.txt', 'dest'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|protected root/);

    // 7. mv of protected root itself is refused
    res = await executeIosBuiltinArgv(['mv', env.sandbox, path.join(env.sandbox, 'moved-root')], {
      cwd: env.sandbox,
    });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /refusing to move protected root/);
  } finally {
    env.cleanup();
  }
});

test('cp and cp -r block overwriting outside symlinks, dangling links, and escaping symlinks in source trees', async () => {
  const env = makeSandboxPair();
  try {
    const outsideFile = path.join(env.outside, 'secret.txt');
    const outsideNew = path.join(env.outside, 'created-by-cp.txt');
    const outsideDir = path.join(env.outside, 'ext-dir');
    fs.writeFileSync(outsideFile, 'original-secret', 'utf8');
    fs.mkdirSync(outsideDir, { recursive: true });
    fs.writeFileSync(path.join(outsideDir, 'ext.txt'), 'ext-content', 'utf8');

    const srcFile = path.join(env.sandbox, 'src.txt');
    fs.writeFileSync(srcFile, 'attacker-data', 'utf8');

    // 1. cp into destIsDir where dest/src.txt is a symlink pointing to outside existing file
    const destDir = path.join(env.sandbox, 'dest-dir');
    fs.mkdirSync(destDir);
    fs.symlinkSync(outsideFile, path.join(destDir, 'src.txt'));

    let res = await executeIosBuiltinArgv(['cp', 'src.txt', 'dest-dir'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideFile, 'utf8'), 'original-secret');

    // 2. cp into destIsDir where dest/src2.txt is a dangling symlink pointing outside
    fs.writeFileSync(path.join(env.sandbox, 'src2.txt'), 'attacker-data-2', 'utf8');
    fs.symlinkSync(outsideNew, path.join(destDir, 'src2.txt'));

    res = await executeIosBuiltinArgv(['cp', 'src2.txt', 'dest-dir'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNew), false);

    // 3. cp to direct destination that is a dangling symlink pointing outside
    fs.symlinkSync(outsideNew, path.join(env.sandbox, 'direct-dangling-cp'));
    res = await executeIosBuiltinArgv(['cp', 'src.txt', 'direct-dangling-cp'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNew), false);

    // 4. cp into destIsDir where target is a symlink to protected root
    fs.writeFileSync(path.join(env.sandbox, 'root-target.txt'), 'x', 'utf8');
    fs.symlinkSync(env.sandbox, path.join(destDir, 'root-target.txt'));
    res = await executeIosBuiltinArgv(['cp', 'root-target.txt', 'dest-dir'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|protected root/);

    // 5. cp -r with source tree containing symlink pointing outside sandbox (file, dir, or dangling)
    const badTree = path.join(env.sandbox, 'bad-tree');
    fs.mkdirSync(path.join(badTree, 'nested'), { recursive: true });
    fs.writeFileSync(path.join(badTree, 'ok.txt'), 'ok', 'utf8');
    fs.symlinkSync(outsideFile, path.join(badTree, 'nested', 'escape-file'));

    res = await executeIosBuiltinArgv(['cp', '-r', 'bad-tree', 'bad-tree-copy'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);

    // Also test dangling symlink inside source tree pointing outside
    fs.unlinkSync(path.join(badTree, 'nested', 'escape-file'));
    fs.symlinkSync(outsideNew, path.join(badTree, 'nested', 'escape-dangling'));
    res = await executeIosBuiltinArgv(['cp', '-r', 'bad-tree', 'bad-tree-copy2'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);

    // 6. cp -r into existing dest tree containing pre-planted symlink pointing outside
    const cleanTree = path.join(env.sandbox, 'clean-tree');
    fs.mkdirSync(path.join(cleanTree, 'sub'), { recursive: true });
    fs.writeFileSync(path.join(cleanTree, 'sub', 'item.txt'), 'overwrite-attempt', 'utf8');

    const plantedDest = path.join(env.sandbox, 'planted-dest');
    fs.mkdirSync(path.join(plantedDest, 'clean-tree', 'sub'), { recursive: true });
    fs.symlinkSync(outsideFile, path.join(plantedDest, 'clean-tree', 'sub', 'item.txt'));

    res = await executeIosBuiltinArgv(['cp', '-rf', 'clean-tree', 'planted-dest'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideFile, 'utf8'), 'original-secret');

    // 7. cp -r with a safe in-sandbox symlink succeeds normally
    const goodTree = path.join(env.sandbox, 'good-tree');
    fs.mkdirSync(goodTree);
    fs.writeFileSync(path.join(goodTree, 'real.txt'), 'hello-real', 'utf8');
    fs.symlinkSync(path.join(goodTree, 'real.txt'), path.join(goodTree, 'safe-link.txt'));

    res = await executeIosBuiltinArgv(['cp', '-r', 'good-tree', 'good-tree-copy'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 0, res.stderr.toString('utf8'));
    assert.equal(fs.readFileSync(path.join(env.sandbox, 'good-tree-copy', 'real.txt'), 'utf8'), 'hello-real');
  } finally {
    env.cleanup();
  }
});

test('gzip and gunzip block overwriting symlinks on derived output paths while preserving normal roundtrip', async () => {
  const env = makeSandboxPair();
  try {
    const outsideVictim = path.join(env.outside, 'victim.dat');
    const outsideNew = path.join(env.outside, 'gzip-created.dat');
    fs.writeFileSync(outsideVictim, 'do-not-touch', 'utf8');

    // 1. gzip foo.txt when foo.txt.gz is a symlink to an outside file
    const fooPath = path.join(env.sandbox, 'foo.txt');
    fs.writeFileSync(fooPath, 'hello-gzip', 'utf8');
    fs.symlinkSync(outsideVictim, path.join(env.sandbox, 'foo.txt.gz'));

    let res = await executeIosBuiltinArgv(['gzip', 'foo.txt'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|symbolic link|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideVictim, 'utf8'), 'do-not-touch');
    assert.equal(fs.existsSync(fooPath), true);

    // 2. gzip bar.txt when bar.txt.gz is a dangling symlink pointing outside
    const barPath = path.join(env.sandbox, 'bar.txt');
    fs.writeFileSync(barPath, 'hello-dangling', 'utf8');
    fs.symlinkSync(outsideNew, path.join(env.sandbox, 'bar.txt.gz'));

    res = await executeIosBuiltinArgv(['gzip', 'bar.txt'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|symbolic link|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNew), false);
    assert.equal(fs.existsSync(barPath), true);

    // 3. gunzip / gzip -d when derived output (abs.slice(0, -3)) is a symlink pointing outside (existing or dangling)
    const bazGzPath = path.join(env.sandbox, 'baz.txt.gz');
    fs.writeFileSync(bazGzPath, zlib.gzipSync(Buffer.from('decompressed-payload', 'utf8')));
    fs.symlinkSync(outsideVictim, path.join(env.sandbox, 'baz.txt'));

    res = await executeIosBuiltinArgv(['gunzip', 'baz.txt.gz'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|symbolic link|outside sandbox root/);
    assert.equal(fs.readFileSync(outsideVictim, 'utf8'), 'do-not-touch');
    assert.equal(fs.existsSync(bazGzPath), true);

    const quxGzPath = path.join(env.sandbox, 'qux.txt.gz');
    fs.writeFileSync(quxGzPath, zlib.gzipSync(Buffer.from('decompressed-payload-2', 'utf8')));
    fs.symlinkSync(outsideNew, path.join(env.sandbox, 'qux.txt'));

    res = await executeIosBuiltinArgv(['gzip', '-d', 'qux.txt.gz'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|symbolic link|outside sandbox root/);
    assert.equal(fs.existsSync(outsideNew), false);
    assert.equal(fs.existsSync(quxGzPath), true);

    // 4. gzip/gunzip also refuses to overwrite an in-sandbox symlink at derived output path
    const insideTarget = path.join(env.sandbox, 'inside-target.txt');
    fs.writeFileSync(insideTarget, 'keep-me', 'utf8');
    const localGz = path.join(env.sandbox, 'local.txt.gz');
    fs.writeFileSync(localGz, zlib.gzipSync(Buffer.from('overwrite-me', 'utf8')));
    fs.symlinkSync(insideTarget, path.join(env.sandbox, 'local.txt'));

    res = await executeIosBuiltinArgv(['gunzip', 'local.txt.gz'], { cwd: env.sandbox });
    assert.equal(res.exitCode, 1);
    assert.match(res.stderr.toString('utf8'), /EACCES|symbolic link/);
    assert.equal(fs.readFileSync(insideTarget, 'utf8'), 'keep-me');

    // 5. Normal gzip & gunzip roundtrip works as expected
    fs.writeFileSync(path.join(env.sandbox, 'normal.txt'), 'roundtrip-ok\n', 'utf8');
    const roundtrip = await executeIosShellScript(
      'gzip normal.txt && [ -f normal.txt.gz ] && gunzip normal.txt.gz && cat normal.txt',
      { cwd: env.sandbox },
    );
    assert.equal(roundtrip.exitCode, 0, roundtrip.stderr.toString('utf8'));
    assert.equal(roundtrip.stdout.toString('utf8'), 'roundtrip-ok\n');
  } finally {
    env.cleanup();
  }
});
