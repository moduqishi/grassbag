import { randomBytes } from 'node:crypto';
import {
  closeSync,
  constants as fsConstants,
  fstatSync,
  lstatSync,
  mkdirSync,
  openSync,
  readSync,
  renameSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import { lstat, mkdir, open, rename, unlink } from 'node:fs/promises';
import { basename, dirname, isAbsolute, join, relative, sep } from 'node:path';
import { ignoreCleanupError } from './diagnostics.js';

export const OPEN_NOFOLLOW = fsConstants.O_NOFOLLOW || 0;
export const OPEN_READ_NOFOLLOW_FLAGS = fsConstants.O_RDONLY | OPEN_NOFOLLOW;
export const OPEN_READ_NONBLOCK_FLAGS = OPEN_READ_NOFOLLOW_FLAGS | (fsConstants.O_NONBLOCK || 0);
export const OPEN_WRITE_EXCL_FLAGS = fsConstants.O_WRONLY | fsConstants.O_CREAT | fsConstants.O_EXCL | OPEN_NOFOLLOW;

export function isPathWithinRoot(candidatePath, rootPath) {
  if (typeof rootPath !== 'string' || !rootPath || typeof candidatePath !== 'string' || !candidatePath) {
    return false;
  }
  const rel = relative(rootPath, candidatePath);
  if (rel === '') return true;
  if (rel === '..' || rel.startsWith(`..${sep}`) || rel.startsWith('../')) return false;
  return !isAbsolute(rel);
}

export function isStrictlyWithinRoot(candidatePath, rootPath) {
  return isPathWithinRoot(candidatePath, rootPath) && relative(rootPath, candidatePath) !== '';
}

export async function ensureSafeDir(dirPath, { mode = 0o700, errorMessage } = {}) {
  let st;
  try {
    st = await lstat(dirPath);
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
    await mkdir(dirPath, { recursive: true, mode });
    st = await lstat(dirPath);
  }
  if (st.isSymbolicLink() || !st.isDirectory()) {
    throw new Error(errorMessage || `refusing to use symlink or non-directory: ${dirPath}`);
  }
  return st;
}

export function ensureSafeDirSync(dirPath, { mode = 0o700, errorMessage } = {}) {
  let st;
  try {
    st = lstatSync(dirPath);
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
    mkdirSync(dirPath, { recursive: true, mode });
    st = lstatSync(dirPath);
  }
  if (st.isSymbolicLink() || !st.isDirectory()) {
    throw new Error(errorMessage || `refusing to use symlink or non-directory: ${dirPath}`);
  }
  return st;
}

export async function readFdBounded(
  fh,
  maxBytes,
  { rejectIfExceeds = true, onTooLarge = null, chunkSize = 65_536, usePosition = false } = {},
) {
  const limit = Number.isFinite(maxBytes) && maxBytes >= 0 ? Math.floor(maxBytes) : Number.MAX_SAFE_INTEGER;
  const readCap = rejectIfExceeds && limit < Number.MAX_SAFE_INTEGER ? limit + 1 : limit;
  if (readCap <= 0) return Buffer.alloc(0);
  const buf = Buffer.allocUnsafe(Math.min(chunkSize, Math.max(1, readCap)));
  const chunks = [];
  let total = 0;
  while (total < readCap) {
    const { bytesRead } = await fh.read(buf, 0, Math.min(buf.length, readCap - total), usePosition ? total : null);
    if (bytesRead <= 0) break;
    total += bytesRead;
    if (rejectIfExceeds && total > limit) {
      throw onTooLarge ? onTooLarge(total) : new Error(`file exceeds max size (${limit} bytes)`);
    }
    chunks.push(Buffer.from(buf.subarray(0, bytesRead)));
  }
  return chunks.length === 0 ? Buffer.alloc(0) : (chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, total));
}

export function readRegularFileBoundedSync(filePath, maxBytes, { rejectEmpty = false } = {}) {
  let fd = -1;
  try {
    if (!OPEN_NOFOLLOW && lstatSync(filePath).isSymbolicLink()) return null;
    fd = openSync(filePath, OPEN_READ_NONBLOCK_FLAGS);
    const st = fstatSync(fd);
    if (!st.isFile() || !Number.isFinite(st.size) || st.size > maxBytes || (rejectEmpty && st.size <= 0)) {
      return null;
    }
    const cap = maxBytes + 1;
    const buf = Buffer.allocUnsafe(Math.min(65_536, Math.max(1, cap)));
    const chunks = [];
    let total = 0;
    while (total < cap) {
      const n = readSync(fd, buf, 0, Math.min(buf.length, cap - total), null);
      if (n === 0) break;
      total += n;
      if (total > maxBytes) return null;
      chunks.push(Buffer.from(buf.subarray(0, n)));
    }
    if (rejectEmpty && total === 0) return null;
    return chunks.length === 0 ? Buffer.alloc(0) : (chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, total));
  } catch (err) {
    ignoreCleanupError(err);
    return null;
  } finally {
    if (fd !== -1) {
      try { closeSync(fd); } catch (err) { ignoreCleanupError(err); }
    }
  }
}

export async function writeFileExclusiveNoFollow(tmpPath, data, { encoding, mode = 0o600 } = {}) {
  let fh = null;
  try {
    fh = await open(tmpPath, OPEN_WRITE_EXCL_FLAGS, mode);
    if (Buffer.isBuffer(data)) await fh.writeFile(data);
    else if (encoding) await fh.writeFile(data, encoding);
    else await fh.writeFile(data);
    await fh.close();
    fh = null;
  } catch (err) {
    const created = fh !== null;
    if (fh) await fh.close().catch(ignoreCleanupError);
    if (created) await unlink(tmpPath).catch(ignoreCleanupError);
    throw err;
  }
}

export async function assertTargetRegularOrMissing(targetPath, onUnsafe) {
  let st;
  try {
    st = await lstat(targetPath);
  } catch (err) {
    if (err?.code === 'ENOENT') return null;
    throw err;
  }
  if (st.isSymbolicLink() || st.isDirectory() || !st.isFile()) {
    if (onUnsafe) onUnsafe(st);
    else {
      throw Object.assign(new Error(`refusing to overwrite unsafe target: ${basename(targetPath)}`), {
        code: st.isDirectory() ? 'EISDIR' : (st.isSymbolicLink() ? 'ELOOP' : 'EPERM'),
      });
    }
  }
  return st;
}

export async function writeFileAtomicSafe(
  targetPath,
  data,
  {
    encoding,
    mode = 0o600,
    ensureDir = false,
    dirMode = 0o700,
    tmpPath,
    beforeRename,
    onUnsafeTarget,
    checkTargetBefore = false,
  } = {},
) {
  if (ensureDir) await ensureSafeDir(dirname(targetPath), { mode: dirMode });
  if (checkTargetBefore) await assertTargetRegularOrMissing(targetPath, onUnsafeTarget);
  const tmp = tmpPath || join(dirname(targetPath), `.${basename(targetPath)}.${randomBytes(8).toString('hex')}.tmp`);
  let created = false;
  try {
    await writeFileExclusiveNoFollow(tmp, data, { encoding, mode });
    created = true;
    if (beforeRename && (await beforeRename(tmp)) === false) {
      await unlink(tmp).catch(ignoreCleanupError);
      created = false;
      return false;
    }
    await assertTargetRegularOrMissing(targetPath, onUnsafeTarget);
    await rename(tmp, targetPath);
    created = false;
    return true;
  } catch (err) {
    if (created) await unlink(tmp).catch(ignoreCleanupError);
    throw err;
  }
}

export function writeFileAtomicSafeSync(
  targetPath,
  data,
  { encoding, mode = 0o600, ensureDir = true, dirMode = 0o700 } = {},
) {
  if (ensureDir) ensureSafeDirSync(dirname(targetPath), { mode: dirMode });
  const tmp = join(dirname(targetPath), `.${basename(targetPath)}.${randomBytes(6).toString('hex')}.tmp`);
  let fd = -1;
  let created = false;
  try {
    fd = openSync(tmp, OPEN_WRITE_EXCL_FLAGS, mode);
    created = true;
    if (Buffer.isBuffer(data)) writeFileSync(fd, data);
    else if (encoding) writeFileSync(fd, data, encoding);
    else writeFileSync(fd, data);
    closeSync(fd);
    fd = -1;
    try {
      const st = lstatSync(targetPath);
      if (st.isSymbolicLink() || st.isDirectory() || !st.isFile()) {
        throw Object.assign(new Error(`refusing to overwrite unsafe target: ${basename(targetPath)}`), {
          code: st.isDirectory() ? 'EISDIR' : (st.isSymbolicLink() ? 'ELOOP' : 'EPERM'),
        });
      }
    } catch (err) {
      if (err?.code !== 'ENOENT') throw err;
    }
    renameSync(tmp, targetPath);
    created = false;
  } catch (err) {
    if (fd !== -1) {
      try { closeSync(fd); } catch (ce) { ignoreCleanupError(ce); }
    }
    if (created) {
      try { unlinkSync(tmp); } catch (ce) { ignoreCleanupError(ce); }
    }
    throw err;
  }
}
