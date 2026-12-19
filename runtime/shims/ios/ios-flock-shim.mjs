/**
 * GrassBag iOS File Lock Stand-in (`ios-flock-shim.mjs`)
 * Replaces `@deepseek-ai/node-addon-system` / `flock` inside iOS NodeMobile (--no-addons).
 * Within a single iOS app sandbox process, in-process descriptor locking prevents concurrent writers.
 */
import fs from 'node:fs';

/** @type {Map<string, number>} fileKey ("dev:ino") -> owner fd */
const locksByFileKey = new Map();
/** @type {Map<number, string>} fd -> fileKey ("dev:ino") */
const fileKeyByFd = new Map();

function getFileKey(fd) {
  const stat = fs.fstatSync(fd);
  return `${stat.dev}:${stat.ino}`;
}

function isOwnerAliveForFile(ownerFd, expectedFileKey) {
  try {
    return getFileKey(ownerFd) === expectedFileKey;
  } catch {
    return false;
  }
}

export async function tryLockExclusive(fd) {
  if (!Number.isInteger(fd) || fd < 0) {
    throw Object.assign(new TypeError(`invalid descriptor: ${fd}`), {
      code: 'EBADF',
      syscall: 'flock',
    });
  }

  let fileKey;
  try {
    fileKey = getFileKey(fd);
  } catch (err) {
    throw Object.assign(new Error(`flock failed: ${err?.message || 'bad file descriptor'}`), {
      code: err?.code || 'EBADF',
      syscall: 'flock',
    });
  }

  // If this numeric fd previously held a lock on another file (e.g. closed and reused by OS),
  // release that stale mapping before acquiring the new lock.
  const prevKeyForFd = fileKeyByFd.get(fd);
  if (prevKeyForFd !== undefined && prevKeyForFd !== fileKey) {
    fileKeyByFd.delete(fd);
    if (locksByFileKey.get(prevKeyForFd) === fd) {
      locksByFileKey.delete(prevKeyForFd);
    }
  }

  const ownerFd = locksByFileKey.get(fileKey);
  if (ownerFd !== undefined) {
    if (ownerFd === fd) {
      fileKeyByFd.set(fd, fileKey);
      return;
    }
    if (isOwnerAliveForFile(ownerFd, fileKey)) {
      throw Object.assign(
        new Error(`Resource temporarily unavailable: file already locked by fd ${ownerFd}`),
        {
          code: 'EAGAIN',
          syscall: 'flock',
        },
      );
    }
    // Reclaim stale lock whose owner fd was silently closed or reused for another file.
    locksByFileKey.delete(fileKey);
    if (fileKeyByFd.get(ownerFd) === fileKey) {
      fileKeyByFd.delete(ownerFd);
    }
  }

  locksByFileKey.set(fileKey, fd);
  fileKeyByFd.set(fd, fileKey);
}

export async function unlock(fd) {
  const fileKey = fileKeyByFd.get(fd);
  if (fileKey !== undefined) {
    fileKeyByFd.delete(fd);
    if (locksByFileKey.get(fileKey) === fd) {
      locksByFileKey.delete(fileKey);
    }
  }
}

export default {
  tryLockExclusive,
  unlock,
};
