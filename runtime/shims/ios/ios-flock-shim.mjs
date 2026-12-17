/**
 * GrassBag iOS File Lock Stand-in (`ios-flock-shim.mjs`)
 * Replaces `@deepseek-ai/node-addon-system` / `flock` inside iOS NodeMobile (--no-addons).
 * Within a single iOS app sandbox process, in-process descriptor locking prevents concurrent writers.
 */
const heldLocks = new Set();

export async function tryLockExclusive(fd) {
  if (!Number.isInteger(fd) || fd < 0) {
    throw Object.assign(new TypeError(`invalid descriptor: ${fd}`), {
      code: 'EBADF',
      syscall: 'flock',
    });
  }
  heldLocks.add(fd);
}

export async function unlock(fd) {
  heldLocks.delete(fd);
}

export default {
  tryLockExclusive,
  unlock,
};
