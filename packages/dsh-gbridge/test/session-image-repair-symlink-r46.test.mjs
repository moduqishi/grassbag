import test from 'node:test';
import assert from 'node:assert/strict';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  symlinkSync,
  unlinkSync,
  utimesSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  collectSessionLogFiles,
  hasLegacyInlineImageRepairCompleted,
  legacyInlineImageRepairStampPath,
  repairLegacyInlineImageSessions,
  repairSessionFile,
} from '../lib/session-image-repair.js';

const TINY_JPEG_B64 = Buffer.from([
  0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0xff, 0xd9,
]).toString('base64');

function makeLegacySessionJsonl(seq = 1) {
  const header = JSON.stringify({ type: 'header', version: 4, sessionId: `sess-${seq}` });
  const badEvent = JSON.stringify({
    seq,
    type: 'message',
    data: {
      role: 'tool',
      message: {
        role: 'tool',
        toolCallId: `call_${seq}`,
        content: [
          { type: 'text', text: 'screenshot' },
          { type: 'image', data: TINY_JPEG_B64, mimeType: 'image/jpeg' },
        ],
      },
    },
  });
  return `${header}\n${badEvent}\n`;
}

function makeAttachments(onSave) {
  let count = 0;
  return {
    async saveImage(input) {
      count += 1;
      if (typeof onSave === 'function') {
        await onSave(input, count);
      }
      return {
        attachmentId: `att_r46_${count}`,
        mediaType: input.mediaType,
        bytes: input.data.length,
        width: 100,
        height: 100,
        name: input.name,
      };
    },
  };
}

test('repairSessionFile rejects symlink and non-regular session files without touching target', async () => {
  const baseDir = mkdtempSync(join(tmpdir(), 'gb-r46-repair-sym-'));
  try {
    const outsideDir = join(baseDir, 'outside');
    const sessionsDir = join(baseDir, 'sessions');
    mkdirSync(outsideDir, { recursive: true });
    mkdirSync(sessionsDir, { recursive: true });

    const victimPath = join(outsideDir, 'victim.jsonl');
    const originalVictim = makeLegacySessionJsonl(10);
    writeFileSync(victimPath, originalVictim, 'utf8');

    const symlinkPath = join(sessionsDir, 'session.jsonl');
    symlinkSync(victimPath, symlinkPath);

    await assert.rejects(
      () => repairSessionFile(symlinkPath, { attachments: makeAttachments(), expectedRootDir: sessionsDir }),
      /symlink|non-regular/i,
    );
    assert.equal(readFileSync(victimPath, 'utf8'), originalVictim, 'victim file must remain untouched');
    assert.equal(lstatSync(symlinkPath).isSymbolicLink(), true, 'symlink itself must remain untouched');

    // Non-regular file (directory named session.jsonl)
    const dirAsFile = join(sessionsDir, 'dir-as-session.jsonl');
    mkdirSync(dirAsFile);
    await assert.rejects(
      () => repairSessionFile(dirAsFile, { attachments: makeAttachments(), expectedRootDir: sessionsDir }),
      /symlink|non-regular/i,
    );
  } finally {
    rmSync(baseDir, { recursive: true, force: true });
  }
});

test('repairSessionFile enforces expectedRootDir via realpath and blocks symlinked parent escape', async () => {
  const baseDir = mkdtempSync(join(tmpdir(), 'gb-r46-root-'));
  try {
    const rootDir = join(baseDir, 'sessions');
    const outsideDir = join(baseDir, 'outside');
    mkdirSync(join(rootDir, 'legit'), { recursive: true });
    mkdirSync(outsideDir, { recursive: true });

    // 1. Direct outside file rejected
    const outsideSession = join(outsideDir, 'session.jsonl');
    const outsideContent = makeLegacySessionJsonl(1);
    writeFileSync(outsideSession, outsideContent, 'utf8');

    await assert.rejects(
      () => repairSessionFile(outsideSession, { attachments: makeAttachments(), expectedRootDir: rootDir }),
      /outside expected root/i,
    );
    await assert.rejects(
      () =>
        repairSessionFile(join(rootDir, '..', 'outside', 'session.jsonl'), {
          attachments: makeAttachments(),
          expectedRootDir: rootDir,
        }),
      /outside expected root/i,
    );
    assert.equal(readFileSync(outsideSession, 'utf8'), outsideContent);

    // 2. File reached through a symlinked parent directory under rootDir rejected
    const symlinkParent = join(rootDir, 'escaped-parent');
    symlinkSync(outsideDir, symlinkParent);
    await assert.rejects(
      () =>
        repairSessionFile(join(symlinkParent, 'session.jsonl'), {
          attachments: makeAttachments(),
          expectedRootDir: rootDir,
        }),
      /outside expected root/i,
    );
    assert.equal(readFileSync(outsideSession, 'utf8'), outsideContent);

    // 3. Symlinked expectedRootDir itself rejected
    const symlinkRoot = join(baseDir, 'sessions-link');
    symlinkSync(rootDir, symlinkRoot);
    const legitFile = join(rootDir, 'legit', 'session.jsonl');
    writeFileSync(legitFile, makeLegacySessionJsonl(2), 'utf8');
    await assert.rejects(
      () => repairSessionFile(legitFile, { attachments: makeAttachments(), expectedRootDir: symlinkRoot }),
      /symlink|non-directory/i,
    );

    // 4. Legitimate regular file inside expectedRootDir succeeds cleanly without stray temp files
    const res = await repairSessionFile(legitFile, {
      attachments: makeAttachments(),
      expectedRootDir: rootDir,
    });
    assert.equal(res.changed, true);
    assert.equal(res.repairedBlocks, 1);
    assert.deepEqual(readdirSync(join(rootDir, 'legit')), ['session.jsonl']);
    assert.match(readFileSync(legitFile, 'utf8'), /att_r46_1/);
  } finally {
    rmSync(baseDir, { recursive: true, force: true });
  }
});

test('repairSessionFile aborts atomic replace on TOCTOU symlink swap and inode replacement', async () => {
  const baseDir = mkdtempSync(join(tmpdir(), 'gb-r46-toctou-'));
  try {
    const rootDir = join(baseDir, 'sessions');
    const outsideDir = join(baseDir, 'outside');
    mkdirSync(rootDir, { recursive: true });
    mkdirSync(outsideDir, { recursive: true });

    // Case 1: target is swapped with a symlink during saveImage()
    const victimFile = join(outsideDir, 'victim.txt');
    writeFileSync(victimFile, 'DO-NOT-OVERWRITE', 'utf8');

    const swapTarget = join(rootDir, 'swap-session.jsonl');
    writeFileSync(swapTarget, makeLegacySessionJsonl(3), 'utf8');

    await assert.rejects(
      () =>
        repairSessionFile(swapTarget, {
          expectedRootDir: rootDir,
          attachments: makeAttachments(() => {
            unlinkSync(swapTarget);
            symlinkSync(victimFile, swapTarget);
          }),
        }),
      /symlink|non-regular/i,
    );
    assert.equal(readFileSync(victimFile, 'utf8'), 'DO-NOT-OVERWRITE', 'victim must not be overwritten');
    assert.equal(lstatSync(swapTarget).isSymbolicLink(), true);
    assert.equal(
      readdirSync(rootDir).some((n) => n.includes('.tmp')),
      false,
      'no stray tmp files should remain after TOCTOU abort',
    );

    // Case 2: target is replaced with a different inode having the exact same size and mtimeMs
    const inoDir = join(rootDir, 'ino-case');
    mkdirSync(inoDir, { recursive: true });
    const inoTarget = join(inoDir, 'session.jsonl');
    const originalText = makeLegacySessionJsonl(4);
    writeFileSync(inoTarget, originalText, 'utf8');
    const origStat = lstatSync(inoTarget);
    const sameSizeReplacement = 'X'.repeat(Buffer.byteLength(originalText, 'utf8'));

    await assert.rejects(
      () =>
        repairSessionFile(inoTarget, {
          expectedRootDir: rootDir,
          attachments: makeAttachments(() => {
            // Keep original inode busy via a temp link so the OS allocates a brand-new inode
            const keepOldInode = join(baseDir, 'hold-old-inode');
            unlinkSync(inoTarget);
            writeFileSync(keepOldInode, 'hold', 'utf8');
            writeFileSync(inoTarget, sameSizeReplacement, 'utf8');
            utimesSync(inoTarget, origStat.atime, origStat.mtime);
          }),
        }),
      /modified concurrently/i,
    );
    assert.equal(
      readFileSync(inoTarget, 'utf8'),
      sameSizeReplacement,
      'newly replaced file with different inode must not be overwritten',
    );
    assert.deepEqual(readdirSync(inoDir), ['session.jsonl']);
  } finally {
    rmSync(baseDir, { recursive: true, force: true });
  }
});

test('collectSessionLogFiles blocks rootDir/dshHome symlink escape and skips symlink entries', async () => {
  const baseDir = mkdtempSync(join(tmpdir(), 'gb-r46-collect-'));
  try {
    const outsideDir = join(baseDir, 'outside');
    mkdirSync(join(outsideDir, 'proj', 's1'), { recursive: true });
    const outsideFile = join(outsideDir, 'proj', 's1', 'session.jsonl');
    writeFileSync(outsideFile, makeLegacySessionJsonl(5), 'utf8');

    // 1. Symlinked sessions rootDir -> returns empty
    const homeWithSymlinkSessions = join(baseDir, 'home-sym-sessions');
    mkdirSync(homeWithSymlinkSessions, { recursive: true });
    const symSessions = join(homeWithSymlinkSessions, 'sessions');
    symlinkSync(outsideDir, symSessions);
    assert.deepEqual(
      await collectSessionLogFiles(symSessions, 3, { dshHome: homeWithSymlinkSessions }),
      [],
    );

    // 2. Symlinked dshHome -> returns empty
    const realHome = join(baseDir, 'real-home');
    mkdirSync(join(realHome, 'sessions', 'proj', 's2'), { recursive: true });
    const realSession = join(realHome, 'sessions', 'proj', 's2', 'session.jsonl');
    writeFileSync(realSession, makeLegacySessionJsonl(6), 'utf8');

    const symHome = join(baseDir, 'sym-home');
    symlinkSync(realHome, symHome);
    assert.deepEqual(
      await collectSessionLogFiles(join(symHome, 'sessions'), 3, { dshHome: symHome }),
      [],
    );

    // 3. rootDir outside dshHome -> returns empty
    assert.deepEqual(
      await collectSessionLogFiles(outsideDir, 3, { dshHome: realHome }),
      [],
    );

    // 4. Inside a valid tree, symlinked subdirectories and symlinked session files are skipped
    symlinkSync(outsideDir, join(realHome, 'sessions', 'sym-subdir'));
    mkdirSync(join(realHome, 'sessions', 'proj', 's-link'), { recursive: true });
    symlinkSync(outsideFile, join(realHome, 'sessions', 'proj', 's-link', 'session.jsonl'));

    const collected = await collectSessionLogFiles(join(realHome, 'sessions'), 3, { dshHome: realHome });
    assert.deepEqual(collected, [realSession]);
  } finally {
    rmSync(baseDir, { recursive: true, force: true });
  }
});

test('repairLegacyInlineImageSessions fails closed on symlinked stamp or symlinked dshHome', async () => {
  const baseDir = mkdtempSync(join(tmpdir(), 'gb-r46-stamp-'));
  try {
    const outsideDir = join(baseDir, 'outside');
    mkdirSync(outsideDir, { recursive: true });
    const victimStampTarget = join(outsideDir, 'victim-config.json');
    writeFileSync(victimStampTarget, '{"secret":true}', 'utf8');

    // Case 1: Pre-planted symlink at .gbridge-legacy-image-repair-v1.json
    const dshHome = join(baseDir, 'dsh-home');
    const sessionDir = join(dshHome, 'sessions', 'proj', 'sess-1');
    mkdirSync(sessionDir, { recursive: true });
    writeFileSync(join(sessionDir, 'session.jsonl'), makeLegacySessionJsonl(7), 'utf8');

    const stampPath = legacyInlineImageRepairStampPath(dshHome);
    symlinkSync(victimStampTarget, stampPath);

    assert.equal(
      hasLegacyInlineImageRepairCompleted(dshHome),
      false,
      'symlinked stamp must not be treated as completed',
    );

    const warnings = [];
    const res = await repairLegacyInlineImageSessions({
      dshHome,
      attachments: makeAttachments(),
      logger: { warn: (...args) => warnings.push(args.join(' ')) },
    });
    assert.equal(res.skipped, false);
    assert.equal(res.scannedFiles, 1);
    assert.equal(res.filesRepaired, 1);

    assert.equal(
      readFileSync(victimStampTarget, 'utf8'),
      '{"secret":true}',
      'victim file pointed to by stamp symlink must remain untouched',
    );
    assert.equal(lstatSync(stampPath).isSymbolicLink(), true, 'stamp symlink must not be replaced');
    assert.equal(
      readdirSync(dshHome).some((n) => n.includes('.tmp')),
      false,
      'no stray tmp files should remain in dshHome',
    );
    assert.equal(
      warnings.some((w) => /symlink|stamp/i.test(w)),
      true,
      'should log warning when refusing symlink stamp',
    );

    // Case 2: Symlinked dshHome refuses to scan or write stamp to target
    const outsideHome = join(baseDir, 'outside-home');
    mkdirSync(join(outsideHome, 'sessions', 'proj', 's-out'), { recursive: true });
    const outsideSession = join(outsideHome, 'sessions', 'proj', 's-out', 'session.jsonl');
    const outsideSessionText = makeLegacySessionJsonl(8);
    writeFileSync(outsideSession, outsideSessionText, 'utf8');

    const symDshHome = join(baseDir, 'sym-dsh-home');
    symlinkSync(outsideHome, symDshHome);

    const symRes = await repairLegacyInlineImageSessions({
      dshHome: symDshHome,
      attachments: makeAttachments(),
      logger: { warn: () => {} },
    });
    assert.equal(symRes.scannedFiles, 0);
    assert.equal(symRes.filesRepaired, 0);
    assert.equal(readFileSync(outsideSession, 'utf8'), outsideSessionText);
    assert.equal(
      existsSync(legacyInlineImageRepairStampPath(outsideHome)),
      false,
      'stamp must not be written into symlinked dshHome target',
    );

    // Case 3: Normal dshHome writes stamp atomically with no stray tmp files
    const normalHome = join(baseDir, 'normal-home');
    mkdirSync(join(normalHome, 'sessions', 'proj', 's-ok'), { recursive: true });
    writeFileSync(join(normalHome, 'sessions', 'proj', 's-ok', 'session.jsonl'), makeLegacySessionJsonl(9), 'utf8');

    const okRes = await repairLegacyInlineImageSessions({
      dshHome: normalHome,
      attachments: makeAttachments(),
    });
    assert.equal(okRes.scannedFiles, 1);
    assert.equal(okRes.filesRepaired, 1);
    assert.equal(hasLegacyInlineImageRepairCompleted(normalHome), true);
    const normalStamp = legacyInlineImageRepairStampPath(normalHome);
    assert.equal(lstatSync(normalStamp).isFile(), true);
    assert.equal(lstatSync(normalStamp).isSymbolicLink(), false);
    assert.equal(
      readdirSync(normalHome).some((n) => n.includes('.tmp')),
      false,
      'no stray tmp files should remain after atomic stamp write',
    );
  } finally {
    rmSync(baseDir, { recursive: true, force: true });
  }
});
