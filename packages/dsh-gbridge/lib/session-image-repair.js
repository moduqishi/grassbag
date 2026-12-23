import { createHash, randomBytes } from 'node:crypto';
import { lstatSync } from 'node:fs';
import { lstat, open, readdir, realpath, rename, unlink } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { promisify } from 'node:util';
import * as zlib from 'node:zlib';
import {
  imageExtensionForMediaType,
  normalizeImageMediaType,
  toCanonicalImageAttachmentRef,
} from './content-contract.js';
import { ignoreCleanupError } from './diagnostics.js';
import {
  isPathWithinRoot as isPathInsideRoot,
  OPEN_READ_NONBLOCK_FLAGS,
  readFdBounded,
  writeFileAtomicSafe,
  writeFileExclusiveNoFollow,
} from './safe-fs.js';

export { imageExtensionForMediaType, normalizeImageMediaType, toCanonicalImageAttachmentRef };

const zlibConstants = zlib.constants;
function requireZstdFn(name) {
  const fn = zlib[name];
  if (typeof fn !== 'function') {
    throw new Error(`Node.js >= 22.15.0 is required for built-in zlib.${name} (current: ${process.versions?.node ?? 'unknown'})`);
  }
  return fn;
}
const zstdCompressSync = (...args) => requireZstdFn('zstdCompressSync')(...args);
const zstdDecompressSync = (...args) => requireZstdFn('zstdDecompressSync')(...args);
let _zstdCompressAsync = null;
let _zstdDecompressAsync = null;
function zstdCompressAsync(buf, opts) {
  if (!_zstdCompressAsync) _zstdCompressAsync = promisify(requireZstdFn('zstdCompress'));
  return opts !== undefined ? _zstdCompressAsync(buf, opts) : _zstdCompressAsync(buf);
}
function zstdDecompressAsync(buf, opts) {
  if (!_zstdDecompressAsync) _zstdDecompressAsync = promisify(requireZstdFn('zstdDecompress'));
  return opts !== undefined ? _zstdDecompressAsync(buf, opts) : _zstdDecompressAsync(buf);
}

export const MAX_SESSION_REPAIR_FILE_BYTES = 64 * 1024 * 1024;
export const MAX_ZSTD_DECOMPRESSED_BYTES = 64 * 1024 * 1024;

const ZSTD_MAGIC = 0xFD2FB528;
const ZSTD_SKIPPABLE_MAGIC_MASK = 0xFFFFFFF0;
const ZSTD_SKIPPABLE_MAGIC_BASE = 0x184D2A50;

const ZSTD_CHECKSUM_OPTIONS = (zlibConstants && typeof zlibConstants.ZSTD_c_checksumFlag === 'number')
  ? { params: { [zlibConstants.ZSTD_c_checksumFlag]: 1 } }
  : undefined;

/**
 * RFC 8878 structural scanner for DSH's concatenated multi-frame Zstandard session logs
 * (Node's one-shot `zstdDecompressSync` stops after frame 0!).
 */
export function scanZstdFrames(buffer) {
  const frames = [];
  let offset = 0;
  while (offset < buffer.length) {
    const start = offset;
    if (buffer.length - offset < 4) return { frames, tornStart: start };
    const magic = buffer.readUInt32LE(offset);
    // RFC 8878 §3.1.2 skippable metadata frames (`0x184D2A50`..`0x184D2A5F`).
    if ((magic & ZSTD_SKIPPABLE_MAGIC_MASK) === ZSTD_SKIPPABLE_MAGIC_BASE) {
      if (buffer.length - offset < 8) return { frames, tornStart: start };
      const skipBytes = buffer.readUInt32LE(offset + 4);
      if (buffer.length - offset < 8 + skipBytes) return { frames, tornStart: start };
      offset += 8 + skipBytes;
      continue;
    }
    if (magic !== ZSTD_MAGIC) {
      throw new Error(`invalid zstd frame magic at byte ${offset}`);
    }
    offset += 4;
    if (offset === buffer.length) return { frames, tornStart: start };
    const descriptor = buffer.readUInt8(offset);
    offset += 1;
    if ((descriptor & 0x18) !== 0) {
      throw new Error(`reserved zstd frame header bit at byte ${offset - 1}`);
    }
    const contentSizeFlag = descriptor >>> 6;
    const singleSegment = (descriptor & 0x20) !== 0;
    const checksum = (descriptor & 0x04) !== 0;
    const dictionaryFlag = descriptor & 0x03;
    const dictionaryBytes = dictionaryFlag === 3 ? 4 : dictionaryFlag;
    const contentSizeBytes = contentSizeFlag === 0
      ? (singleSegment ? 1 : 0)
      : (1 << contentSizeFlag);
    const remainingHeaderBytes = (singleSegment ? 0 : 1) + dictionaryBytes + contentSizeBytes;
    if (buffer.length - offset < remainingHeaderBytes) return { frames, tornStart: start };
    offset += remainingHeaderBytes;

    for (;;) {
      if (buffer.length - offset < 3) return { frames, tornStart: start };
      const blockHeader = buffer.readUIntLE(offset, 3);
      offset += 3;
      const lastBlock = (blockHeader & 1) !== 0;
      const blockType = (blockHeader >>> 1) & 0x03;
      const blockSize = blockHeader >>> 3;
      if (blockType === 0x03) {
        throw new Error(`reserved zstd block type at byte ${offset - 3}`);
      }
      const payloadBytes = blockType === 0x01 ? 1 : blockSize;
      if (buffer.length - offset < payloadBytes) return { frames, tornStart: start };
      offset += payloadBytes;
      if (lastBlock) break;
    }

    if (checksum) {
      if (buffer.length - offset < 4) return { frames, tornStart: start };
      offset += 4;
    }
    frames.push({ start, end: offset });
  }
  return { frames, tornStart: undefined };
}

export function decodeConcatenatedZstd(buffer, { maxOutputLength = MAX_ZSTD_DECOMPRESSED_BYTES } = {}) {
  const limit = Number.isFinite(maxOutputLength) && maxOutputLength > 0
    ? Math.floor(maxOutputLength)
    : MAX_ZSTD_DECOMPRESSED_BYTES;
  const { frames } = scanZstdFrames(buffer);
  const parts = [];
  let total = 0;
  for (const frame of frames) {
    const remaining = limit - total;
    if (remaining <= 0) break;
    let chunk;
    try {
      chunk = zstdDecompressSync(buffer.subarray(frame.start, frame.end), { maxOutputLength: remaining });
    } catch {
      continue;
    }
    total += chunk.length;
    parts.push(chunk);
  }
  return Buffer.concat(parts, total).toString('utf8');
}

export async function decodeConcatenatedZstdAsync(buffer, { maxOutputLength = MAX_ZSTD_DECOMPRESSED_BYTES } = {}) {
  const limit = Number.isFinite(maxOutputLength) && maxOutputLength > 0
    ? Math.floor(maxOutputLength)
    : MAX_ZSTD_DECOMPRESSED_BYTES;
  const { frames } = scanZstdFrames(buffer);
  if (frames.length === 0) return '';
  const parts = [];
  let total = 0;
  for (const frame of frames) {
    const remaining = limit - total;
    if (remaining <= 0) break;
    let chunk;
    try {
      chunk = await zstdDecompressAsync(buffer.subarray(frame.start, frame.end), { maxOutputLength: remaining });
    } catch {
      continue;
    }
    total += chunk.length;
    parts.push(chunk);
  }
  return Buffer.concat(parts, total).toString('utf8');
}

function isLegacyInlineImageBlock(block) {
  if (!block || typeof block !== 'object') return false;
  if (block.type !== 'image') return false;
  return !(block.attachment && typeof block.attachment === 'object' && typeof block.attachment.attachmentId === 'string' && block.attachment.attachmentId.length > 0);
}

function collectContentArrays(record) {
  const arrays = [];
  if (!record || typeof record !== 'object') return arrays;
  if (Array.isArray(record.data?.message?.content)) arrays.push(record.data.message.content);
  if (Array.isArray(record.event?.data?.message?.content)) arrays.push(record.event.data.message.content);
  if (Array.isArray(record.message?.content)) arrays.push(record.message.content);
  if (Array.isArray(record.data?.content)) arrays.push(record.data.content);
  return arrays;
}

async function repairJsonlChunk(text, filePath, { attachments, logger, onAttachmentWriteFailed }) {
  // Fast O(N) substring bailout: frames without image blocks skip JSON parsing completely.
  if (!text.includes('"type":"image"') && !text.includes('"type": "image"')) {
    return { changed: false, text, repairedBlocks: 0, fallbackBlocks: 0 };
  }
  const hasTrailingNewline = text.endsWith('\n');
  const lines = hasTrailingNewline ? text.slice(0, -1).split('\n') : text.split('\n');
  let repairedBlocks = 0;
  let fallbackBlocks = 0;
  let changed = false;

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (!line || (!line.includes('"type":"image"') && !line.includes('"type": "image"'))) {
      continue;
    }
    let parsed;
    try {
      parsed = JSON.parse(line);
    } catch {
      continue;
    }
    const contentArrays = collectContentArrays(parsed);
    let lineMutated = false;
    for (const arr of contentArrays) {
      for (let j = 0; j < arr.length; j++) {
        const block = arr[j];
        if (!isLegacyInlineImageBlock(block)) continue;

        let migrated = null;
        if (
          attachments &&
          typeof attachments.saveImage === 'function' &&
          typeof block.data === 'string' &&
          block.data.trim().length > 0
        ) {
          const mediaType = normalizeImageMediaType(block.mimeType ?? block.mediaType);
          const buf = Buffer.from(block.data.trim(), 'base64');
          if (buf.length > 0) {
            const ext = imageExtensionForMediaType(mediaType);
            const saveInput = {
              data: buf,
              mediaType,
              name: typeof block.name === 'string' && block.name.trim()
                ? block.name.trim()
                : `migrated-screenshot-${parsed?.seq ?? i}-${j}.${ext}`,
            };
            try {
              const ref = await attachments.saveImage(saveInput);
              const canonical = toCanonicalImageAttachmentRef(ref);
              if (canonical) {
                migrated = { type: 'image', attachment: canonical };
              }
            } catch (err) {
              if (err?.code === 'ENOSPC') {
                throw err;
              }
              const errSig = `${err?.code ?? ''} ${err?.message ?? ''} ${JSON.stringify(err?.details ?? '')}`;
              if (typeof onAttachmentWriteFailed === 'function' && errSig.includes('ATTACHMENT_WRITE_FAILED')) {
                try {
                  const digest = createHash('sha256').update(buf).digest('hex');
                  const healed = await onAttachmentWriteFailed(digest);
                  if (healed > 0) {
                    const retryRef = await attachments.saveImage(saveInput);
                    const canonical = toCanonicalImageAttachmentRef(retryRef);
                    if (canonical) {
                      migrated = { type: 'image', attachment: canonical };
                    }
                  }
                } catch (retryErr) {
                  if (retryErr?.code === 'ENOSPC') throw retryErr;
                }
              }
              if (!migrated) {
                logger?.warn?.(`[gbridge] failed to migrate inline image in ${filePath} seq=${parsed?.seq ?? i}:`, err?.message || err);
              }
            }
          }
        }

        if (migrated) {
          arr[j] = migrated;
          repairedBlocks++;
        } else {
          // Never leave a dangling `{ type: 'image' }` block without `attachment` — that crashes
          // `dsh-llm-pi-ai` and `dsh-llm-deepseek` on every subsequent resume of this session!
          arr[j] = {
            type: 'text',
            text: '[screenshot omitted: legacy inline image block migrated for compatibility]',
          };
          fallbackBlocks++;
        }
        lineMutated = true;
      }
    }
    if (lineMutated) {
      lines[i] = JSON.stringify(parsed);
      changed = true;
    }
  }

  if (!changed) {
    return { changed: false, text, repairedBlocks: 0, fallbackBlocks: 0 };
  }
  return {
    changed: true,
    text: `${lines.join('\n')}${hasTrailingNewline ? '\n' : ''}`,
    repairedBlocks,
    fallbackBlocks,
  };
}

export async function repairSessionFile(
  filePath,
  {
    attachments,
    logger,
    onAttachmentWriteFailed,
    expectedRootDir,
    maxBytes = MAX_SESSION_REPAIR_FILE_BYTES,
    maxDecompressedBytes = MAX_ZSTD_DECOMPRESSED_BYTES,
  } = {},
) {
  if (!filePath) {
    return { changed: false, repairedBlocks: 0, fallbackBlocks: 0 };
  }
  let initialStat;
  try {
    initialStat = await lstat(filePath);
  } catch (err) {
    if (err?.code === 'ENOENT') {
      return { changed: false, repairedBlocks: 0, fallbackBlocks: 0 };
    }
    throw err;
  }
  if (initialStat.isSymbolicLink() || !initialStat.isFile()) {
    throw new Error(`refusing to repair symlink or non-regular session file: ${filePath}`);
  }

  let realExpectedRoot = null;
  if (expectedRootDir) {
    const rootLstat = await lstat(expectedRootDir);
    if (rootLstat.isSymbolicLink() || !rootLstat.isDirectory()) {
      throw new Error(`refusing to repair session file under symlink or non-directory root: ${expectedRootDir}`);
    }
    realExpectedRoot = await realpath(expectedRootDir);
    const realParent = await realpath(dirname(filePath));
    const realFile = await realpath(filePath);
    if (!isPathInsideRoot(realParent, realExpectedRoot) || !isPathInsideRoot(realFile, realExpectedRoot)) {
      throw new Error(`refusing to repair session file outside expected root: ${filePath}`);
    }
  }

  const fileLimit = Number.isFinite(maxBytes) && maxBytes > 0 ? Math.floor(maxBytes) : MAX_SESSION_REPAIR_FILE_BYTES;
  const decompLimit = Number.isFinite(maxDecompressedBytes) && maxDecompressedBytes > 0
    ? Math.floor(maxDecompressedBytes)
    : MAX_ZSTD_DECOMPRESSED_BYTES;

  let rawBytes;
  let readFh = null;
  try {
    readFh = await open(filePath, OPEN_READ_NONBLOCK_FLAGS);
    const fdStat = await readFh.stat();
    if (!fdStat.isFile() || fdStat.ino !== initialStat.ino || fdStat.dev !== initialStat.dev) {
      throw new Error(`session file ${filePath} changed identity during open; aborting repair`);
    }
    const makeTooLargeError = () => Object.assign(
      new Error(`session file ${filePath} exceeds max repair size (${fileLimit} bytes)`),
      { code: 'ERR_FILE_TOO_LARGE' },
    );
    if (fdStat.size > fileLimit) throw makeTooLargeError();
    rawBytes = await readFdBounded(readFh, fileLimit, { onTooLarge: makeTooLargeError });
  } catch (err) {
    if (err?.code === 'ENOENT') {
      return { changed: false, repairedBlocks: 0, fallbackBlocks: 0 };
    }
    if (err?.code === 'ELOOP') {
      throw new Error(`refusing to repair symlink session file: ${filePath}`);
    }
    throw err;
  } finally {
    if (readFh) {
      await readFh.close().catch(ignoreCleanupError);
    }
  }
  const isZstd = filePath.endsWith('.zstd');
  if (rawBytes.length === 0) {
    return { changed: false, repairedBlocks: 0, fallbackBlocks: 0 };
  }

  let outBytes;
  let repairedBlocks = 0;
  let fallbackBlocks = 0;
  let changed = false;

  if (isZstd) {
    let scan;
    try {
      scan = scanZstdFrames(rawBytes);
    } catch (err) {
      logger?.warn?.(`[gbridge] skipping unreadable zstd session file ${filePath}:`, err?.message || err);
      return { changed: false, repairedBlocks: 0, fallbackBlocks: 0 };
    }
    const outputFrames = [];
    let cursor = 0;
    let totalDecompressed = 0;
    for (const frame of scan.frames) {
      if (frame.start > cursor) {
        // Preserve any skippable metadata frames bit-for-bit.
        outputFrames.push(rawBytes.subarray(cursor, frame.start));
      }
      cursor = frame.end;
      const slice = rawBytes.subarray(frame.start, frame.end);
      const remaining = decompLimit - totalDecompressed;
      if (remaining <= 0) {
        logger?.warn?.(`[gbridge] skipping oversized zstd session file ${filePath}: decompressed size exceeds ${decompLimit} bytes`);
        return { changed: false, repairedBlocks: 0, fallbackBlocks: 0 };
      }
      let frameBuf;
      try {
        frameBuf = await zstdDecompressAsync(slice, { maxOutputLength: remaining });
      } catch (err) {
        logger?.warn?.(`[gbridge] skipping corrupt or oversized zstd frame in ${filePath}:`, err?.message || err);
        return { changed: false, repairedBlocks: 0, fallbackBlocks: 0 };
      }
      totalDecompressed += frameBuf.length;
      const frameText = frameBuf.toString('utf8');
      const res = await repairJsonlChunk(frameText, filePath, { attachments, logger, onAttachmentWriteFailed });
      if (res.changed) {
        const repairedBuf = Buffer.from(res.text, 'utf8');
        const compressed = await zstdCompressAsync(repairedBuf, ZSTD_CHECKSUM_OPTIONS);
        const verifyLimit = Math.max(decompLimit, repairedBuf.length);
        if ((await zstdDecompressAsync(compressed, { maxOutputLength: verifyLimit })).toString('utf8') !== res.text) {
          throw new Error(`zstd frame verification mismatch while repairing ${filePath}`);
        }
        outputFrames.push(compressed);
        repairedBlocks += res.repairedBlocks;
        fallbackBlocks += res.fallbackBlocks;
        changed = true;
      } else {
        outputFrames.push(slice);
      }
    }
    if (!changed) {
      return { changed: false, repairedBlocks: 0, fallbackBlocks: 0 };
    }
    const tailLimit = scan.tornStart !== undefined ? scan.tornStart : rawBytes.length;
    if (cursor < tailLimit) {
      outputFrames.push(rawBytes.subarray(cursor, tailLimit));
    }
    if (scan.tornStart !== undefined && scan.tornStart < rawBytes.length) {
      outputFrames.push(rawBytes.subarray(scan.tornStart));
    }
    outBytes = Buffer.concat(outputFrames);
  } else {
    const rawText = rawBytes.toString('utf8');
    const res = await repairJsonlChunk(rawText, filePath, { attachments, logger, onAttachmentWriteFailed });
    if (!res.changed) {
      return { changed: false, repairedBlocks: 0, fallbackBlocks: 0 };
    }
    repairedBlocks = res.repairedBlocks;
    fallbackBlocks = res.fallbackBlocks;
    changed = true;
    outBytes = Buffer.from(res.text, 'utf8');
  }

  if (realExpectedRoot) {
    const preWriteRealParent = await realpath(dirname(filePath));
    if (!isPathInsideRoot(preWriteRealParent, realExpectedRoot)) {
      throw new Error(`session file parent directory escaped expected root during repair: ${filePath}`);
    }
  }

  const tmpPath = `${filePath}.gbridge-repair.${process.pid}.${randomBytes(8).toString('hex')}.tmp`;
  let tmpCreated = false;
  try {
    await writeFileExclusiveNoFollow(tmpPath, outBytes, { mode: 0o600 });
    tmpCreated = true;

    if (realExpectedRoot) {
      const currentRealParent = await realpath(dirname(filePath));
      if (!isPathInsideRoot(currentRealParent, realExpectedRoot)) {
        throw new Error(`session file parent directory escaped expected root during repair: ${filePath}`);
      }
    }

    const currentStat = await lstat(filePath);
    if (currentStat.isSymbolicLink() || !currentStat.isFile()) {
      throw new Error(`session file ${filePath} became a symlink or non-regular file during repair; aborting atomic replace`);
    }
    if (
      currentStat.ino !== initialStat.ino ||
      currentStat.size !== initialStat.size ||
      currentStat.mtimeMs !== initialStat.mtimeMs
    ) {
      throw new Error(`session file ${filePath} was modified concurrently during repair; aborting atomic replace`);
    }
    await rename(tmpPath, filePath);
    tmpCreated = false;
  } catch (err) {
    if (tmpCreated) {
      await unlink(tmpPath).catch(ignoreCleanupError);
    }
    throw err;
  }

  logger?.info?.(
    `[gbridge] repaired legacy inline image session ${filePath} (migrated=${repairedBlocks}, fallback=${fallbackBlocks})`,
  );
  return { changed: true, repairedBlocks, fallbackBlocks };
}

export async function collectSessionLogFiles(rootDir, maxDepth = 3, { dshHome } = {}) {
  const found = [];
  if (!rootDir) return found;

  let realDshHome = null;
  if (dshHome) {
    let dshHomeStat;
    try {
      dshHomeStat = await lstat(dshHome);
    } catch {
      return found;
    }
    if (dshHomeStat.isSymbolicLink() || !dshHomeStat.isDirectory()) {
      return found;
    }
    try {
      realDshHome = await realpath(dshHome);
    } catch {
      return found;
    }
  }

  let rootStat;
  try {
    rootStat = await lstat(rootDir);
  } catch {
    return found;
  }
  if (rootStat.isSymbolicLink() || !rootStat.isDirectory()) {
    return found;
  }
  let realRootDir;
  try {
    realRootDir = await realpath(rootDir);
  } catch {
    return found;
  }
  if (realDshHome && !isPathInsideRoot(realRootDir, realDshHome)) {
    return found;
  }

  const walk = async (dir, depth) => {
    if (depth > maxDepth) return;
    if (depth > 0) {
      try {
        const dirStat = await lstat(dir);
        if (dirStat.isSymbolicLink() || !dirStat.isDirectory()) return;
        const realDir = await realpath(dir);
        if (!isPathInsideRoot(realDir, realRootDir)) return;
      } catch {
        return;
      }
    }
    let entries;
    try {
      entries = await readdir(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const ent of entries) {
      if (ent.isSymbolicLink()) continue;
      const full = join(dir, ent.name);
      if (ent.isDirectory()) {
        await walk(full, depth + 1);
      } else if (
        ent.isFile() &&
        (ent.name === 'session.v4.jsonl.zstd' ||
          ent.name === 'session.v4.jsonl' ||
          ent.name === 'session.jsonl')
      ) {
        try {
          const st = await lstat(full);
          if (st.isSymbolicLink() || !st.isFile()) continue;
        } catch {
          continue;
        }
        found.push(full);
      }
    }
  };
  await walk(rootDir, 0);
  return found;
}

const LEGACY_REPAIR_STAMP_NAME = '.gbridge-legacy-image-repair-v1.json';

export function legacyInlineImageRepairStampPath(dshHome) {
  return dshHome ? join(dshHome, LEGACY_REPAIR_STAMP_NAME) : '';
}

export function hasLegacyInlineImageRepairCompleted(dshHome) {
  if (!dshHome || process.env.GBRIDGE_FORCE_LEGACY_IMAGE_SCAN === '1') return false;
  try {
    const homeStat = lstatSync(dshHome);
    if (homeStat.isSymbolicLink() || !homeStat.isDirectory()) return false;
    const stampStat = lstatSync(legacyInlineImageRepairStampPath(dshHome));
    return stampStat.isFile() && !stampStat.isSymbolicLink();
  } catch {
    return false;
  }
}

async function writeLegacyRepairStamp(dshHome, payload) {
  const homeStat = await lstat(dshHome);
  if (homeStat.isSymbolicLink() || !homeStat.isDirectory()) {
    throw new Error(`refusing to write legacy repair stamp into symlink or non-directory dshHome: ${dshHome}`);
  }
  const realDshHome = await realpath(dshHome);
  const stamp = legacyInlineImageRepairStampPath(dshHome);
  const realStampParent = await realpath(dirname(stamp));
  if (realStampParent !== realDshHome) {
    throw new Error(`legacy repair stamp parent escaped dshHome: ${stamp}`);
  }

  let existingStampStat = null;
  try {
    existingStampStat = await lstat(stamp);
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
  }
  if (existingStampStat && (existingStampStat.isSymbolicLink() || !existingStampStat.isFile())) {
    throw new Error(`refusing to overwrite symlink or non-regular legacy repair stamp: ${stamp}`);
  }

  const tmpStamp = join(realDshHome, `${LEGACY_REPAIR_STAMP_NAME}.tmp.${process.pid}.${randomBytes(8).toString('hex')}`);
  await writeFileAtomicSafe(join(realDshHome, LEGACY_REPAIR_STAMP_NAME), JSON.stringify(payload), {
    encoding: 'utf8',
    mode: 0o600,
    tmpPath: tmpStamp,
    beforeRename: async () => {
      const recheckHomeStat = await lstat(dshHome);
      if (recheckHomeStat.isSymbolicLink() || !recheckHomeStat.isDirectory()) {
        throw new Error(`dshHome became a symlink or non-directory before stamp rename: ${dshHome}`);
      }
      if ((await realpath(dshHome)) !== realDshHome) {
        throw new Error(`dshHome realpath changed before stamp rename: ${dshHome}`);
      }
    },
    onUnsafeTarget: () => {
      throw new Error(`refusing to overwrite symlink or non-regular legacy repair stamp: ${stamp}`);
    },
  });
}

/**
 * Idempotently scans `<dshHome>/sessions` and repairs any historical sessions containing
 * legacy inline `{ type: 'image', data, mimeType }` tool results (e.g. from older `phone_screenshot`).
 * Persists a one-time completion marker in `<dshHome>` so subsequent DSH startups skip the
 * full multi-frame Zstd decompression sweep in O(1) (< 0.1ms).
 */
export async function repairLegacyInlineImageSessions({
  dshHome,
  attachments,
  logger,
  force = false,
  onAttachmentWriteFailed,
} = {}) {
  if (!force && hasLegacyInlineImageRepairCompleted(dshHome)) {
    return { scannedFiles: 0, filesRepaired: 0, repairedBlocks: 0, fallbackBlocks: 0, skipped: true };
  }
  const sessionsRoot = dshHome ? join(dshHome, 'sessions') : '';
  const files = await collectSessionLogFiles(sessionsRoot, 3, { dshHome });
  let filesRepaired = 0;
  let repairedBlocks = 0;
  let fallbackBlocks = 0;
  let failedFiles = 0;
  for (let i = 0; i < files.length; i++) {
    const filePath = files[i];
    // Yield between session files so a large historical archive never starves Node's UDS/HTTP boot!
    if (i > 0) {
      await new Promise((resolve) => setImmediate(resolve));
    }
    try {
      const res = await repairSessionFile(filePath, {
        attachments,
        logger,
        onAttachmentWriteFailed,
        expectedRootDir: sessionsRoot,
      });
      if (res.changed) {
        filesRepaired++;
        repairedBlocks += res.repairedBlocks;
        fallbackBlocks += res.fallbackBlocks;
      }
    } catch (err) {
      failedFiles++;
      logger?.warn?.(`[gbridge] legacy image repair failed for ${filePath}:`, err?.message || err);
    }
  }
  if (dshHome && failedFiles === 0) {
    try {
      await writeLegacyRepairStamp(dshHome, {
        version: 1,
        completedAt: Date.now(),
        scannedFiles: files.length,
        filesRepaired,
      });
    } catch (err) {
      logger?.warn?.(`[gbridge] failed to write legacy image repair stamp in ${dshHome}:`, err?.message || err);
      ignoreCleanupError(err);
    }
  }
  return { scannedFiles: files.length, filesRepaired, repairedBlocks, fallbackBlocks, skipped: false };
}
