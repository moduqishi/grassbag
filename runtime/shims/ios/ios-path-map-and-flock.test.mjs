import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

async function withIosPathEnv(envOverrides, fn) {
  const keys = ['GRASSBAG_IOS_HOST_HOME', 'DSH_IOS_DOCUMENTS', 'GRASSBAG_IOS_SHARED_TMP'];
  const prev = new Map();
  for (const k of keys) {
    prev.set(k, process.env[k]);
    if (envOverrides[k] === undefined) {
      delete process.env[k];
    } else {
      process.env[k] = envOverrides[k];
    }
  }
  try {
    const mod = await import(`./ios-path-map.mjs?r20=${Date.now()}-${Math.random()}`);
    await fn(mod);
  } finally {
    for (const k of keys) {
      const oldVal = prev.get(k);
      if (oldVal === undefined) delete process.env[k];
      else process.env[k] = oldVal;
    }
  }
}

test('hostPathToGuest enforces strict guest root boundaries and blocks traversal bypasses', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-r20-host2guest-'));
  const homeDir = path.join(tmp, 'home');
  const docsDir = path.join(tmp, 'Documents');
  const sharedTmpDir = path.join(tmp, 'shared-tmp');
  fs.mkdirSync(path.join(homeDir, 'workspace'), { recursive: true });
  fs.mkdirSync(docsDir, { recursive: true });
  fs.mkdirSync(sharedTmpDir, { recursive: true });

  try {
    await withIosPathEnv(
      {
        GRASSBAG_IOS_HOST_HOME: homeDir,
        DSH_IOS_DOCUMENTS: docsDir,
        GRASSBAG_IOS_SHARED_TMP: sharedTmpDir,
      },
      ({ hostPathToGuest }) => {
        // Valid host mounts
        assert.equal(hostPathToGuest(homeDir), '/root');
        assert.equal(hostPathToGuest(path.join(homeDir, 'workspace', 'app')), '/root/workspace/app');
        assert.equal(hostPathToGuest(docsDir), '/var/grassbag/documents');
        assert.equal(hostPathToGuest(sharedTmpDir), '/tmp/grassbag-shared');

        // Valid guest-style paths within /root, /tmp, /var/grassbag
        assert.equal(hostPathToGuest('/root'), '/root');
        assert.equal(hostPathToGuest('/root/workspace/./demo/../proj'), '/root/workspace/proj');
        assert.equal(hostPathToGuest('/tmp'), '/tmp');
        assert.equal(hostPathToGuest('/tmp/sub/file.txt'), '/tmp/sub/file.txt');
        assert.equal(hostPathToGuest('/var/grassbag'), '/var/grassbag');
        assert.equal(hostPathToGuest('/var/grassbag/documents/a'), '/var/grassbag/documents/a');

        // Prefix-collision bypass attempts must fall back to /root/workspace
        assert.equal(hostPathToGuest('/root-evil'), '/root/workspace');
        assert.equal(hostPathToGuest('/root-evil/secret'), '/root/workspace');
        assert.equal(hostPathToGuest('/tmp-other'), '/root/workspace');
        assert.equal(hostPathToGuest('/tmp-other/payload'), '/root/workspace');
        assert.equal(hostPathToGuest('/var/grassbag2'), '/root/workspace');
        assert.equal(hostPathToGuest('/var/grassbag-evil/data'), '/root/workspace');

        // Path traversal bypass attempts must fall back to /root/workspace
        assert.equal(hostPathToGuest('/root/../../etc/passwd'), '/root/workspace');
        assert.equal(hostPathToGuest('/root/..'), '/root/workspace');
        assert.equal(hostPathToGuest('/tmp/../../etc/shadow'), '/root/workspace');
        assert.equal(hostPathToGuest('/var/grassbag/../../etc/passwd'), '/root/workspace');
        assert.equal(hostPathToGuest('/root/workspace/../../../outside'), '/root/workspace');

        // Host-side traversal escaping mount root (all the way to /etc/passwd) must fall back to /root/workspace
        const deepEscape = `${homeDir}${'/..'.repeat(12)}/etc/passwd`;
        assert.equal(hostPathToGuest(deepEscape), '/root/workspace');

        // Invalid / empty inputs
        assert.equal(hostPathToGuest(''), '/root/workspace');
        assert.equal(hostPathToGuest(null), '/root/workspace');
        assert.equal(hostPathToGuest(undefined), '/root/workspace');
      },
    );
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('guestPathToHost normalizes guest paths and prevents .. traversal outside host roots', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-r20-guest2host-'));
  const homeDir = path.join(tmp, 'home');
  const docsDir = path.join(tmp, 'Documents');
  const sharedTmpDir = path.join(tmp, 'shared-tmp');
  fs.mkdirSync(homeDir, { recursive: true });
  fs.mkdirSync(docsDir, { recursive: true });
  fs.mkdirSync(sharedTmpDir, { recursive: true });

  try {
    await withIosPathEnv(
      {
        GRASSBAG_IOS_HOST_HOME: homeDir,
        DSH_IOS_DOCUMENTS: docsDir,
        GRASSBAG_IOS_SHARED_TMP: sharedTmpDir,
      },
      ({ guestPathToHost }) => {
        // Valid mappings (including internal .. that stays inside root)
        assert.equal(guestPathToHost('/root'), path.resolve(homeDir));
        assert.equal(guestPathToHost('/root/workspace/demo'), path.join(homeDir, 'workspace', 'demo'));
        assert.equal(guestPathToHost('/root/a/b/../c'), path.join(homeDir, 'a', 'c'));
        assert.equal(guestPathToHost('/var/grassbag/documents'), path.resolve(docsDir));
        assert.equal(guestPathToHost('/var/grassbag/documents/notes/1.md'), path.join(docsDir, 'notes', '1.md'));
        assert.equal(guestPathToHost('/tmp/grassbag-shared'), path.resolve(sharedTmpDir));
        assert.equal(guestPathToHost('/tmp/grassbag-shared/job/out.log'), path.join(sharedTmpDir, 'job', 'out.log'));

        // Traversal escape attempts must NOT map into host roots
        const escapeRoot = guestPathToHost('/root/../../etc/passwd');
        assert.equal(escapeRoot, '/etc/passwd');
        assert.equal(escapeRoot.startsWith(path.resolve(homeDir)), false);

        const escapeRootParent = guestPathToHost('/root/..');
        assert.equal(escapeRootParent, '/');
        assert.equal(escapeRootParent.startsWith(path.resolve(homeDir)), false);

        const escapeDocs = guestPathToHost('/var/grassbag/documents/../../../etc/passwd');
        assert.equal(escapeDocs, '/etc/passwd');
        assert.equal(escapeDocs.startsWith(path.resolve(docsDir)), false);

        const escapeSharedTmp = guestPathToHost('/tmp/grassbag-shared/../secret');
        assert.equal(escapeSharedTmp, '/tmp/secret');
        assert.equal(escapeSharedTmp.startsWith(path.resolve(sharedTmpDir)), false);

        // Sibling prefix collisions must NOT map into host roots
        assert.equal(guestPathToHost('/root-evil/file'), '/root-evil/file');
        assert.equal(guestPathToHost('/var/grassbag/documents-other/file'), '/var/grassbag/documents-other/file');
        assert.equal(guestPathToHost('/tmp/grassbag-shared2/file'), '/tmp/grassbag-shared2/file');

        // Unmounted paths pass through normalized
        assert.equal(guestPathToHost('/usr/bin/env'), '/usr/bin/env');
      },
    );
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('translateArgForGuest respects path/arg boundaries, longest prefix, and translates multiple mounts in one arg', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-r20-translate-arg-'));
  const homeDir = path.join(tmp, 'home');
  // Nested mount inside homeDir to verify longest-prefix-first ordering
  const docsDir = path.join(homeDir, 'Documents');
  const sharedTmpDir = path.join(tmp, 'var', 'tmp');
  fs.mkdirSync(docsDir, { recursive: true });
  fs.mkdirSync(sharedTmpDir, { recursive: true });

  try {
    await withIosPathEnv(
      {
        GRASSBAG_IOS_HOST_HOME: homeDir,
        DSH_IOS_DOCUMENTS: docsDir,
        GRASSBAG_IOS_SHARED_TMP: sharedTmpDir,
      },
      ({ translateArgForGuest }) => {
        // Exact match & flag assignment
        assert.equal(translateArgForGuest(sharedTmpDir), '/tmp/grassbag-shared');
        assert.equal(translateArgForGuest(`--cwd=${homeDir}/workspace`), '--cwd=/root/workspace');

        // Boundary protection: must NOT corrupt sibling prefixes like /var/tmp2 or /var/tmp-other
        assert.equal(translateArgForGuest(`${sharedTmpDir}2`), `${sharedTmpDir}2`);
        assert.equal(translateArgForGuest(`${sharedTmpDir}2/file.txt`), `${sharedTmpDir}2/file.txt`);
        assert.equal(translateArgForGuest(`${sharedTmpDir}-other`), `${sharedTmpDir}-other`);
        assert.equal(translateArgForGuest(`${homeDir}_backup/a`), `${homeDir}_backup/a`);
        assert.equal(translateArgForGuest(`prefix${sharedTmpDir}`), `prefix${sharedTmpDir}`);

        // Multiple mounts in a single colon-separated argument
        assert.equal(
          translateArgForGuest(`${homeDir}/a:${docsDir}/b:${sharedTmpDir}/c`),
          '/root/a:/var/grassbag/documents/b:/tmp/grassbag-shared/c',
        );

        // Multiple mounts in a single shell command / quoted argument + sibling non-match
        assert.equal(
          translateArgForGuest(`cp "${docsDir}/note.md" "${homeDir}/copy.md" && ls ${sharedTmpDir}/x ${sharedTmpDir}2/y`),
          `cp "/var/grassbag/documents/note.md" "/root/copy.md" && ls /tmp/grassbag-shared/x ${sharedTmpDir}2/y`,
        );

        // Repeated occurrence of the same mount in one argument
        assert.equal(
          translateArgForGuest(`${homeDir}/one:${homeDir}/two`),
          '/root/one:/root/two',
        );

        // Empty / non-string pass-through
        assert.equal(translateArgForGuest(''), '');
        assert.equal(translateArgForGuest(null), null);
      },
    );
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('ios-flock-shim enforces dev:ino mutual exclusion, idempotent re-entry, unlock, and stale fd reclamation', async () => {
  const { tryLockExclusive, unlock } = await import(`./ios-flock-shim.mjs?r20=${Date.now()}`);
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gb-r20-flock-'));
  const fileA = path.join(tmp, 'lock-a.txt');
  const fileB = path.join(tmp, 'lock-b.txt');
  const hardlinkA = path.join(tmp, 'lock-a-hardlink.txt');
  fs.writeFileSync(fileA, 'a');
  fs.writeFileSync(fileB, 'b');
  fs.linkSync(fileA, hardlinkA);

  const openFds = [];
  const open = (p) => {
    const fd = fs.openSync(p, 'r+');
    openFds.push(fd);
    return fd;
  };
  const closeIfOpen = (fd) => {
    const idx = openFds.indexOf(fd);
    if (idx !== -1) openFds.splice(idx, 1);
    try {
      fs.closeSync(fd);
    } catch {}
  };

  try {
    // Invalid descriptors throw EBADF with syscall: 'flock'
    await assert.rejects(
      () => tryLockExclusive(-1),
      (err) => err?.code === 'EBADF' && err?.syscall === 'flock',
    );
    await assert.rejects(
      () => tryLockExclusive('bad'),
      (err) => err?.code === 'EBADF' && err?.syscall === 'flock',
    );

    const fdA1 = open(fileA);
    const fdA2 = open(fileA);
    const fdAHard = open(hardlinkA);
    const fdB1 = open(fileB);

    // Acquire lock on fileA with fdA1
    await tryLockExclusive(fdA1);

    // Same fd re-entrant lock is idempotent
    await tryLockExclusive(fdA1);

    // Another live fd to the same file must fail with EAGAIN / flock
    await assert.rejects(
      () => tryLockExclusive(fdA2),
      (err) => err instanceof Error && err.code === 'EAGAIN' && err.syscall === 'flock',
    );

    // Hard link shares the same dev:ino and must also fail with EAGAIN / flock
    await assert.rejects(
      () => tryLockExclusive(fdAHard),
      (err) => err instanceof Error && err.code === 'EAGAIN' && err.syscall === 'flock',
    );

    // Different file (different ino) can be locked concurrently
    await tryLockExclusive(fdB1);

    // Unlock fdA1 allows fdA2 to acquire lock
    await unlock(fdA1);
    await tryLockExclusive(fdA2);

    // Now fdA1 cannot lock while fdA2 holds it
    await assert.rejects(
      () => tryLockExclusive(fdA1),
      (err) => err instanceof Error && err.code === 'EAGAIN' && err.syscall === 'flock',
    );

    // Silently close fdA2 without calling unlock -> stale lock must be reclaimed by fdA1
    closeIfOpen(fdA2);
    await tryLockExclusive(fdA1);

    // Closed fd itself must reject with EBADF / flock
    await assert.rejects(
      () => tryLockExclusive(fdA2),
      (err) => err?.code === 'EBADF' && err?.syscall === 'flock',
    );

    // Clean up active locks
    await unlock(fdA1);
    await unlock(fdB1);
    // Unlocking an already-unlocked fd is a safe no-op
    await unlock(fdA1);
  } finally {
    for (const fd of [...openFds]) {
      closeIfOpen(fd);
    }
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
