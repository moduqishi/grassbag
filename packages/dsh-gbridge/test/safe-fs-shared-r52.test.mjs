import test from 'node:test';
import assert from 'node:assert/strict';
import { chmodSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  assertTargetRegularOrMissing,
  ensureSafeDir,
  ensureSafeDirSync,
  isPathWithinRoot,
  isStrictlyWithinRoot,
  readRegularFileBoundedSync,
  writeFileAtomicSafe,
  writeFileAtomicSafeSync,
} from '../lib/safe-fs.js';

test('safe-fs: path containment helpers enforce root boundary and strictness', () => {
  assert.equal(isPathWithinRoot('/a/b', '/a/b'), true);
  assert.equal(isStrictlyWithinRoot('/a/b', '/a/b'), false);
  assert.equal(isStrictlyWithinRoot('/a/b/c', '/a/b'), true);
  assert.equal(isPathWithinRoot('/a/bc', '/a/b'), false);
  assert.equal(isPathWithinRoot('/a/b/../c', '/a/b'), false);
  assert.equal(isPathWithinRoot('', '/a/b'), false);
});

test('safe-fs: ensureSafeDir and ensureSafeDirSync create 0o700 dirs and reject symlinks/files', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-safe-fs-dir-'));
  try {
    const d1 = join(dir, 'nested', 'async-dir');
    await ensureSafeDir(d1);
    assert.equal(statSync(d1).mode & 0o777, 0o700);

    const d2 = join(dir, 'nested', 'sync-dir');
    ensureSafeDirSync(d2);
    assert.equal(statSync(d2).mode & 0o777, 0o700);

    const link = join(dir, 'sym-dir');
    symlinkSync(d1, link);
    await assert.rejects(() => ensureSafeDir(link), /symlink or non-directory/);
    assert.throws(() => ensureSafeDirSync(link), /symlink or non-directory/);

    const reg = join(dir, 'reg-file');
    writeFileSync(reg, 'x');
    await assert.rejects(() => ensureSafeDir(reg), /symlink or non-directory/);
    assert.throws(() => ensureSafeDirSync(reg), /symlink or non-directory/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('safe-fs: readRegularFileBoundedSync enforces regular file, O_NOFOLLOW, and maxBytes', () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-safe-fs-read-'));
  try {
    const file = join(dir, 'data.txt');
    writeFileSync(file, 'hello world', 'utf8');
    assert.equal(readRegularFileBoundedSync(file, 64)?.toString('utf8'), 'hello world');
    assert.equal(readRegularFileBoundedSync(file, 5), null);

    const empty = join(dir, 'empty.txt');
    writeFileSync(empty, '');
    assert.equal(readRegularFileBoundedSync(empty, 64)?.length, 0);
    assert.equal(readRegularFileBoundedSync(empty, 64, { rejectEmpty: true }), null);

    const link = join(dir, 'link.txt');
    symlinkSync(file, link);
    assert.equal(readRegularFileBoundedSync(link, 64), null);
    assert.equal(readRegularFileBoundedSync(dir, 64), null);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('safe-fs: writeFileAtomicSafe and writeFileAtomicSafeSync enforce 0o600, refuse symlinks/dirs, and clean temp files', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'gb-safe-fs-write-'));
  try {
    const targetA = join(dir, 'a.json');
    const written = await writeFileAtomicSafe(targetA, '{"ok":1}', { encoding: 'utf8' });
    assert.equal(written, true);
    assert.equal(readFileSync(targetA, 'utf8'), '{"ok":1}');
    assert.equal(lstatSync(targetA).mode & 0o777, 0o600);

    const skipped = await writeFileAtomicSafe(targetA, '{"ok":2}', {
      encoding: 'utf8',
      beforeRename: () => false,
    });
    assert.equal(skipped, false);
    assert.equal(readFileSync(targetA, 'utf8'), '{"ok":1}');

    const outside = join(dir, 'outside.txt');
    writeFileSync(outside, 'keep');
    const symTarget = join(dir, 'sym.json');
    symlinkSync(outside, symTarget);
    await assert.rejects(() => writeFileAtomicSafe(symTarget, 'evil', { encoding: 'utf8' }), (e) => e.code === 'ELOOP');
    assert.throws(() => writeFileAtomicSafeSync(symTarget, 'evil', { ensureDir: false }), (e) => e.code === 'ELOOP');
    assert.equal(readFileSync(outside, 'utf8'), 'keep');

    const blockingDir = join(dir, 'dir-target');
    mkdirSync(blockingDir);
    await assert.rejects(() => assertTargetRegularOrMissing(blockingDir), (e) => e.code === 'EISDIR');
    assert.throws(() => writeFileAtomicSafeSync(blockingDir, 'x', { ensureDir: false }), (e) => e.code === 'EISDIR');

    const targetS = join(dir, 'sub', 's.json');
    writeFileAtomicSafeSync(targetS, 'sync-ok', { encoding: 'utf8' });
    assert.equal(readFileSync(targetS, 'utf8'), 'sync-ok');
    assert.equal(lstatSync(targetS).mode & 0o777, 0o600);
    assert.equal(statSync(join(dir, 'sub')).mode & 0o777, 0o700);

    const leftovers = readdirSync(dir).filter((f) => f.endsWith('.tmp'));
    assert.deepEqual(leftovers, []);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
