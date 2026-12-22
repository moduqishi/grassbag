import { execFile } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { copyFile, lstat, mkdir, open, readdir, readFile, realpath, rename, rm, stat, unlink, writeFile } from 'node:fs/promises';
import { constants as fsConstants, existsSync, lstatSync, readFileSync, readlinkSync, realpathSync, statSync } from 'node:fs';
import { request as httpRequest } from 'node:http';
import { homedir, tmpdir } from 'node:os';
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { Transform } from 'node:stream';
import { promisify } from 'node:util';
import { DEFAULT_MAX_UPLOAD_BYTES, GbridgeError, readJsonBody, readRawBody, securityHeaders, sendBinary, sendJson } from '../http-util.js';
import { isEphemeralScratchPath } from '../ephemeral-sessions.js';
import { ignoreCleanupError, logSuppressed } from '../diagnostics.js';
import { searchWorkspaceContent } from '../workspace-search.js';
import { resolveLocalWebServerInfo } from './meta.js';

let archiveInspectorModulePromise = null;
function loadArchiveInspector() {
  if (!archiveInspectorModulePromise) {
    archiveInspectorModulePromise = import('../archive-inspector.js').catch((err) => {
      archiveInspectorModulePromise = null;
      throw err;
    });
  }
  return archiveInspectorModulePromise;
}

const execFileAsync = promisify(execFile);

const OPEN_NOFOLLOW_FLAG = fsConstants.O_NOFOLLOW || 0;
const OPEN_NONBLOCK_FLAG = fsConstants.O_NONBLOCK || 0;
const OPEN_READ_REGULAR_FLAGS = fsConstants.O_RDONLY | OPEN_NOFOLLOW_FLAG | OPEN_NONBLOCK_FLAG;
const OPEN_WRITE_EXCLUSIVE_FLAGS = fsConstants.O_WRONLY | fsConstants.O_CREAT | fsConstants.O_EXCL | OPEN_NOFOLLOW_FLAG;

const MAX_DIFF_PREVIEW_BYTES = 64 * 1024;
const MAX_BINARY_READ_BYTES = 16 * 1024 * 1024;
const MAX_SMALL_TEXT_READ_BYTES = 2 * 1024 * 1024;
const MAX_STREAMED_TEXT_READ_BYTES = 64 * 1024 * 1024;
const LARGE_FILE_PROBE_BYTES = 4096;
const MAX_STREAMED_LINE_CHARS = 256 * 1024;
const MAX_STREAMED_WINDOW_CHARS = 2 * 1024 * 1024;
const BOUNDED_READ_CHUNK_BYTES = 64 * 1024;

function isSymlinkOpenError(err) {
  return err?.code === 'ELOOP' || err?.code === 'EMLINK' || err?.code === 'EFTYPE';
}

async function openRegularWorkspaceFile(fullPath) {
  // On platforms without kernel O_NOFOLLOW (e.g. Windows), pre-check via lstat so symlinks are still rejected.
  if (!OPEN_NOFOLLOW_FLAG) {
    let lst;
    try {
      lst = await lstat(fullPath);
    } catch (err) {
      if (err?.code === 'ENOENT' || err?.code === 'ENOTDIR') {
        throw new GbridgeError(404, 'gbridge/file_not_found', 'requested file does not exist');
      }
      if (err?.code === 'EACCES' || err?.code === 'EPERM') {
        throw new GbridgeError(403, 'gbridge/file_access_denied', 'permission denied reading file');
      }
      throw err;
    }
    if (lst.isSymbolicLink()) {
      throw new GbridgeError(403, 'gbridge/symlink_not_allowed', 'refusing to follow symbolic link');
    }
  }
  let fh;
  try {
    fh = await open(fullPath, OPEN_READ_REGULAR_FLAGS);
  } catch (err) {
    if (isSymlinkOpenError(err)) {
      throw new GbridgeError(403, 'gbridge/symlink_not_allowed', 'refusing to follow symbolic link');
    }
    if (err?.code === 'ENOENT' || err?.code === 'ENOTDIR') {
      throw new GbridgeError(404, 'gbridge/file_not_found', 'requested file does not exist');
    }
    if (err?.code === 'EACCES' || err?.code === 'EPERM') {
      throw new GbridgeError(403, 'gbridge/file_access_denied', 'permission denied reading file');
    }
    if (err?.code === 'EISDIR') {
      throw new GbridgeError(400, 'gbridge/not_a_regular_file', 'requested path is not a regular file');
    }
    throw err;
  }
  try {
    const fdStat = await fh.stat();
    if (!fdStat.isFile()) {
      throw new GbridgeError(400, 'gbridge/not_a_regular_file', 'requested path is not a regular file');
    }
    return { fh, stat: fdStat };
  } catch (err) {
    await fh.close().catch(ignoreCleanupError);
    throw err;
  }
}

export async function readRegularWorkspaceFileBounded(
  fullPath,
  maxBytes,
  { rejectIfExceeds = true, withStat = false, tooLargeMessage = null } = {},
) {
  const limitBytes = Math.max(0, Math.floor(Number(maxBytes) || 0));
  const { fh, stat: fdStat } = await openRegularWorkspaceFile(fullPath);
  try {
    if (rejectIfExceeds && fdStat.size > limitBytes) {
      throw new GbridgeError(
        413,
        'gbridge/file_too_large',
        tooLargeMessage || `file exceeds ${limitBytes} bytes read cap`,
        { details: { size: fdStat.size, maxBytes: limitBytes } },
      );
    }
    const readCap = rejectIfExceeds ? limitBytes + 1 : limitBytes;
    if (readCap === 0) {
      const empty = Buffer.alloc(0);
      return withStat ? { buffer: empty, stat: fdStat } : empty;
    }
    const chunkSize = Math.min(BOUNDED_READ_CHUNK_BYTES, readCap);
    const scratch = Buffer.allocUnsafe(chunkSize);
    const chunks = [];
    let total = 0;
    while (total < readCap) {
      const toRead = Math.min(scratch.length, readCap - total);
      const { bytesRead } = await fh.read(scratch, 0, toRead, total);
      if (bytesRead <= 0) break;
      total += bytesRead;
      if (rejectIfExceeds && total > limitBytes) {
        throw new GbridgeError(
          413,
          'gbridge/file_too_large',
          tooLargeMessage || `file exceeds ${limitBytes} bytes read cap`,
          { details: { size: total, maxBytes: limitBytes } },
        );
      }
      chunks.push(Buffer.from(scratch.subarray(0, bytesRead)));
    }
    const buffer = chunks.length === 0
      ? Buffer.alloc(0)
      : (chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, total));
    return withStat ? { buffer, stat: fdStat } : buffer;
  } finally {
    await fh.close().catch(ignoreCleanupError);
  }
}

export function createUtf16BeSwapTransform() {
  let carry = null;
  const swapper = new Transform({
    transform(chunk, _enc, cb) {
      try {
        const raw = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
        const buf = carry ? Buffer.concat([carry, raw]) : raw;
        const evenLen = buf.length & ~1;
        carry = evenLen < buf.length ? Buffer.from(buf.subarray(evenLen)) : null;
        if (evenLen > 0) {
          const body = Buffer.from(buf.subarray(0, evenLen));
          body.swap16();
          this.push(body);
        }
        cb();
      } catch (err) {
        cb(err);
      }
    },
    flush(cb) {
      carry = null;
      cb();
    },
  });
  swapper.setEncoding('utf16le');
  return swapper;
}

function findNextLineBreak(str, fromIndex) {
  const lf = str.indexOf('\n', fromIndex);
  const cr = str.indexOf('\r', fromIndex);
  if (lf === -1) return cr;
  if (cr === -1) return lf;
  return lf < cr ? lf : cr;
}

export async function readBoundedLineWindowFromStream(
  lineStream,
  {
    offset = 1,
    limit = 400,
    maxLineChars = MAX_STREAMED_LINE_CHARS,
    maxWindowChars = MAX_STREAMED_WINDOW_CHARS,
  } = {},
) {
  const safeOffset = Math.max(1, Math.floor(Number(offset) || 1));
  const safeLimit = Math.max(1, Math.floor(Number(limit) || 400));
  const safeMaxLineChars = Math.max(1, Math.floor(Number(maxLineChars) || MAX_STREAMED_LINE_CHARS));
  const safeMaxWindowChars = Math.max(1, Math.floor(Number(maxWindowChars) || MAX_STREAMED_WINDOW_CHARS));

  const slice = [];
  let lineNo = 0;
  let curLine = '';
  let curLineTruncated = false;
  let hasPendingLineData = false;
  let pendingCR = false;
  let windowChars = 0;
  let hasMoreAfter = false;
  let truncated = false;
  let stopReading = false;

  const trimDanglingHighSurrogate = (s) => {
    if (!s) return s;
    const lastCode = s.charCodeAt(s.length - 1);
    return (lastCode >= 0xd800 && lastCode <= 0xdbff) ? s.slice(0, -1) : s;
  };

  const finalizeCurrentLine = () => {
    lineNo += 1;
    const isTargetLine = lineNo >= safeOffset && slice.length < safeLimit;
    if (isTargetLine) {
      let text = lineNo === 1 ? curLine.replace(/^\uFEFF/, '') : curLine;
      if (curLineTruncated) {
        text = trimDanglingHighSurrogate(text);
        truncated = true;
      }
      const sepCost = slice.length > 0 ? 1 : 0;
      const remainingWindow = safeMaxWindowChars - windowChars - sepCost;
      if (remainingWindow <= 0) {
        truncated = true;
        hasMoreAfter = true;
        stopReading = true;
      } else {
        if (text.length > remainingWindow) {
          text = trimDanglingHighSurrogate(text.slice(0, remainingWindow));
          truncated = true;
          hasMoreAfter = true;
          stopReading = true;
        }
        slice.push(text);
        windowChars += sepCost + text.length;
      }
    }
    curLine = '';
    curLineTruncated = false;
    hasPendingLineData = false;
  };

  const appendSegment = (str, start, end) => {
    if (end <= start) return;
    const currentLineIndex = lineNo + 1;
    if (slice.length >= safeLimit) {
      hasMoreAfter = true;
      stopReading = true;
      return;
    }
    hasPendingLineData = true;
    if (currentLineIndex < safeOffset) {
      return;
    }
    const sepCost = slice.length > 0 ? 1 : 0;
    const remainingWindowForLine = safeMaxWindowChars - windowChars - sepCost - curLine.length;
    if (remainingWindowForLine <= 0) {
      truncated = true;
      if (curLine.length > 0) {
        const text = trimDanglingHighSurrogate(currentLineIndex === 1 ? curLine.replace(/^\uFEFF/, '') : curLine);
        slice.push(text);
        windowChars += sepCost + text.length;
        curLine = '';
      }
      hasPendingLineData = false;
      hasMoreAfter = true;
      stopReading = true;
      return;
    }
    const remainingLineBudget = safeMaxLineChars - curLine.length;
    if (remainingLineBudget <= 0) {
      curLineTruncated = true;
      truncated = true;
      return;
    }
    const stripLeadingBom = currentLineIndex === 1 && curLine.length === 0 && str.charCodeAt(start) === 0xfeff;
    const effStart = stripLeadingBom ? start + 1 : start;
    const effLen = end - effStart;
    if (effLen <= 0) return;
    const maxAllowed = Math.min(remainingLineBudget, remainingWindowForLine);
    if (effLen <= maxAllowed) {
      curLine += str.slice(effStart, end);
    } else {
      curLine += str.slice(effStart, effStart + maxAllowed);
      curLineTruncated = true;
      truncated = true;
      if (remainingWindowForLine <= remainingLineBudget) {
        const finalText = trimDanglingHighSurrogate(curLine);
        slice.push(finalText);
        windowChars += sepCost + finalText.length;
        curLine = '';
        hasPendingLineData = false;
        hasMoreAfter = true;
        stopReading = true;
      }
    }
  };

  for await (const rawChunk of lineStream) {
    const chunk = typeof rawChunk === 'string' ? rawChunk : rawChunk.toString('utf8');
    if (!chunk) continue;
    let pos = 0;
    if (pendingCR) {
      pendingCR = false;
      if (chunk.charCodeAt(0) === 0x0a) {
        pos = 1;
      }
    }
    while (pos < chunk.length) {
      if (slice.length >= safeLimit) {
        hasMoreAfter = true;
        stopReading = true;
        break;
      }
      const nlIdx = findNextLineBreak(chunk, pos);
      if (nlIdx === -1) {
        appendSegment(chunk, pos, chunk.length);
        break;
      }
      if (nlIdx > pos) {
        appendSegment(chunk, pos, nlIdx);
        if (stopReading) break;
      }
      finalizeCurrentLine();
      if (stopReading) break;
      if (chunk.charCodeAt(nlIdx) === 0x0d) {
        if (nlIdx + 1 < chunk.length) {
          pos = chunk.charCodeAt(nlIdx + 1) === 0x0a ? nlIdx + 2 : nlIdx + 1;
        } else {
          pendingCR = true;
          pos = nlIdx + 1;
        }
      } else {
        pos = nlIdx + 1;
      }
    }
    if (stopReading) break;
  }

  if (!stopReading && hasPendingLineData) {
    if (slice.length >= safeLimit) {
      hasMoreAfter = true;
    } else {
      finalizeCurrentLine();
    }
  }

  return {
    text: slice.join('\n'),
    lines: slice.length,
    eof: !hasMoreAfter,
    truncated,
  };
}

function waitForStreamClose(stream) {
  if (!stream || stream.closed || typeof stream.once !== 'function') {
    return Promise.resolve();
  }
  return new Promise((resolveClose) => {
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      stream.off?.('close', finish);
      resolveClose();
    };
    const timer = setTimeout(finish, 250);
    timer.unref?.();
    stream.once('close', finish);
  });
}

export async function readBoundedLineWindowWithEncoding(
  rs,
  {
    encoding = 'utf8',
    offset = 1,
    limit = 400,
    maxLineChars = MAX_STREAMED_LINE_CHARS,
    maxWindowChars = MAX_STREAMED_WINDOW_CHARS,
  } = {},
) {
  let swapper = null;
  let onRsError = null;
  try {
    let lineStream = rs;
    if (encoding === 'utf16be') {
      swapper = createUtf16BeSwapTransform();
      onRsError = (err) => {
        if (swapper && !swapper.destroyed) {
          swapper.destroy(err);
        }
      };
      rs.on('error', onRsError);
      rs.pipe(swapper);
      lineStream = swapper;
    }
    return await readBoundedLineWindowFromStream(lineStream, {
      offset,
      limit,
      maxLineChars,
      maxWindowChars,
    });
  } finally {
    if (swapper) {
      if (onRsError) rs?.off?.('error', onRsError);
      rs?.unpipe?.(swapper);
      if (typeof swapper.listenerCount === 'function' && swapper.listenerCount('error') === 0) {
        swapper.on('error', ignoreCleanupError);
      }
      if (!swapper.destroyed) swapper.destroy();
    }
    if (rs) {
      const closeWait = waitForStreamClose(rs);
      if (typeof rs.listenerCount === 'function' && rs.listenerCount('error') === 0) {
        rs.on('error', ignoreCleanupError);
      }
      if (!rs.destroyed) rs.destroy();
      await closeWait;
    }
  }
}

export async function readRegularWorkspaceFileWindow(
  fullPath,
  {
    encoding = 'utf8',
    offset = 1,
    limit = 400,
    maxFileBytes = MAX_STREAMED_TEXT_READ_BYTES,
    maxLineChars = MAX_STREAMED_LINE_CHARS,
    maxWindowChars = MAX_STREAMED_WINDOW_CHARS,
  } = {},
) {
  let fh = null;
  let fhOwnedByStream = false;
  try {
    const opened = await openRegularWorkspaceFile(fullPath);
    fh = opened.fh;
    const fdStat = opened.stat;
    if (fdStat.size > maxFileBytes) {
      throw new GbridgeError(413, 'gbridge/file_too_large', 'file exceeds 64MB streamed preview cap');
    }
    const streamOpts = encoding === 'utf16be'
      ? { autoClose: true, highWaterMark: BOUNDED_READ_CHUNK_BYTES, start: 2 }
      : encoding === 'utf16le'
        ? { autoClose: true, highWaterMark: BOUNDED_READ_CHUNK_BYTES, start: 2, encoding: 'utf16le' }
        : { autoClose: true, highWaterMark: BOUNDED_READ_CHUNK_BYTES, encoding: 'utf8' };
    const rs = fh.createReadStream(streamOpts);
    fhOwnedByStream = true;
    const windowResult = await readBoundedLineWindowWithEncoding(rs, {
      encoding,
      offset,
      limit,
      maxLineChars,
      maxWindowChars,
    });
    return { ...windowResult, stat: fdStat };
  } finally {
    if (fh && !fhOwnedByStream) {
      await fh.close().catch(ignoreCleanupError);
    }
  }
}

export async function atomicWriteContainedFile(realBase, fullPath, dataBuffer, { createParents = true } = {}) {
  const canonicalBase = typeof realBase === 'string' && realBase
    ? await realpath(realBase).catch(() => '')
    : '';
  if (!canonicalBase) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'workspace base directory could not be resolved');
  }
  const parentDir = dirname(fullPath);
  const leafName = basename(fullPath);
  const preRealParent = resolveRealpathUncached(parentDir);
  if (!preRealParent || !isWithinRoot(preRealParent, canonicalBase)) {
    throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'parent directory escapes workspace root');
  }
  if (createParents) {
    await mkdir(parentDir, { recursive: true });
  }
  let verifiedParent;
  try {
    verifiedParent = await realpath(parentDir);
  } catch (err) {
    if (err?.code === 'ENOENT') {
      throw new GbridgeError(404, 'gbridge/file_not_found', 'parent directory does not exist');
    }
    throw err;
  }
  if (!isWithinRoot(verifiedParent, canonicalBase)) {
    throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'parent directory escapes workspace root');
  }
  const verifiedTargetPath = join(verifiedParent, leafName);
  let existingMode = 0o666;
  let hasExplicitMode = false;
  try {
    const curSt = await lstat(verifiedTargetPath);
    if (curSt.isSymbolicLink()) {
      throw new GbridgeError(403, 'gbridge/symlink_not_allowed', 'refusing to write through symbolic link');
    }
    if (curSt.isDirectory()) {
      throw new GbridgeError(400, 'gbridge/not_a_regular_file', 'target path is a directory');
    }
    if (!curSt.isFile()) {
      throw new GbridgeError(400, 'gbridge/not_a_regular_file', 'target path is not a regular file');
    }
    existingMode = curSt.mode & 0o777;
    hasExplicitMode = true;
  } catch (err) {
    if (err instanceof GbridgeError) throw err;
    if (err?.code !== 'ENOENT') throw err;
  }
  const tmpPath = join(verifiedParent, `.${leafName}.gb-write-${randomUUID().slice(0, 12)}.tmp`);
  const payload = Buffer.isBuffer(dataBuffer) ? dataBuffer : Buffer.from(dataBuffer ?? '');
  let fh = null;
  let createdTmp = false;
  try {
    fh = await open(tmpPath, OPEN_WRITE_EXCLUSIVE_FLAGS, hasExplicitMode ? existingMode : 0o666);
    createdTmp = true;
    let written = 0;
    while (written < payload.length) {
      const { bytesWritten } = await fh.write(payload, written, payload.length - written);
      if (bytesWritten <= 0) {
        throw new Error('short write while writing temporary workspace file');
      }
      written += bytesWritten;
    }
    await fh.close();
    fh = null;
    try {
      const preRenameSt = await lstat(verifiedTargetPath);
      if (preRenameSt.isSymbolicLink()) {
        throw new GbridgeError(403, 'gbridge/symlink_not_allowed', 'refusing to write through symbolic link');
      }
      if (preRenameSt.isDirectory()) {
        throw new GbridgeError(400, 'gbridge/not_a_regular_file', 'target path is a directory');
      }
      if (!preRenameSt.isFile()) {
        throw new GbridgeError(400, 'gbridge/not_a_regular_file', 'target path is not a regular file');
      }
    } catch (err) {
      if (err instanceof GbridgeError) throw err;
      if (err?.code !== 'ENOENT') throw err;
    }
    await rename(tmpPath, verifiedTargetPath);
    createdTmp = false;
  } catch (err) {
    if (fh) {
      await fh.close().catch(ignoreCleanupError);
      fh = null;
    }
    if (createdTmp) {
      await unlink(tmpPath).catch(ignoreCleanupError);
    }
    throw err;
  }
  SAFE_REALPATH_CACHE.clear();
  return lstat(verifiedTargetPath);
}

function resolveContainedCandidate(baseDir, requestedPath, options = {}) {
  // Security boundary check: always resolve live realpaths without touching SAFE_REALPATH_CACHE
  // so symlink swaps cannot bypass containment during any cache TTL window (TOCTOU).
  const realBase = resolveRealpathUncached(baseDir);
  if (!realBase) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'workspace base directory could not be resolved');
  }
  const preserveWhitespace = options?.preserveWhitespace === true;
  const cleanRel = typeof requestedPath === 'string' && requestedPath.length > 0
    ? (preserveWhitespace ? requestedPath : (requestedPath.trim() || '.'))
    : '.';
  const reqIsAbs = isAbsolute(cleanRel);
  const candidate = reqIsAbs ? resolve(cleanRel) : resolve(realBase, cleanRel);
  // Check both lexical resolution and live symlink-resolved target.
  const relLex = relative(realBase, candidate);
  const lexContained = relLex !== '..' && !relLex.startsWith('..' + sep) && !isAbsolute(relLex);
  if (!lexContained) {
    // Allow absolute paths referencing the exact same workspace through a symlinked ancestor
    // (e.g. macOS `/tmp/...` when `realBase` is `/private/tmp/...`), provided an ancestor of
    // `candidate` resolves live to `realBase` and the final target still stays inside `realBase`.
    let aliasedInsideBase = false;
    if (reqIsAbs) {
      let cur = candidate;
      while (true) {
        if (resolveRealpathUncached(cur) === realBase) {
          aliasedInsideBase = true;
          break;
        }
        const parent = dirname(cur);
        if (parent === cur) break;
        cur = parent;
      }
    }
    if (!aliasedInsideBase) {
      throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'requested path escapes workspace root');
    }
  }
  return { realBase, candidate, reqIsAbs };
}

export function assertContainedWorkspacePath(baseDir, requestedPath) {
  const { realBase, candidate } = resolveContainedCandidate(baseDir, requestedPath);
  const realTarget = resolveRealpathUncached(candidate);
  if (!realTarget || (realTarget !== realBase && !realTarget.startsWith(realBase + sep))) {
    throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'resolved symlink escapes workspace root');
  }
  return { realBase, fullPath: realTarget };
}

export function resolveContainedRpcPath(dirPath, rawPath, options = {}) {
  const allowEmptyDot = options?.allowEmptyDot === true;
  if (typeof rawPath === 'string' && rawPath.includes('\0')) {
    throw new GbridgeError(400, 'gbridge/validation_error', 'path must not contain NUL bytes');
  }
  const trimmed = typeof rawPath === 'string' ? rawPath.trim() : '';
  if (!trimmed) {
    if (allowEmptyDot) {
      if (dirPath) {
        assertContainedWorkspacePath(dirPath, '.');
      }
      return '.';
    }
    throw new GbridgeError(400, 'gbridge/validation_error', 'path is required');
  }
  const segments = trimmed.split(/[\\/]+/).filter(Boolean);
  if (segments.includes('..')) {
    throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'requested path escapes workspace root');
  }
  const hasWindowsDrive = /^[A-Za-z]:/.test(trimmed);
  const hasUncOrLeadingBackslash = trimmed.startsWith('\\');
  const hasTildePrefix = trimmed.startsWith('~');
  const hasPosixAbs = trimmed.startsWith('/');
  if (!dirPath) {
    if (isAbsolute(trimmed) || hasPosixAbs || hasUncOrLeadingBackslash || hasWindowsDrive || hasTildePrefix) {
      throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'requested path escapes workspace root');
    }
    const normalized = segments.filter((seg) => seg !== '.').join('/');
    return normalized || '.';
  }
  if (hasTildePrefix || (process.platform !== 'win32' && (hasWindowsDrive || hasUncOrLeadingBackslash))) {
    throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'requested path escapes workspace root');
  }
  const candidateInput = process.platform === 'win32' ? trimmed : trimmed.replace(/\\/g, '/');
  const { realBase, fullPath } = assertContainedWorkspacePath(dirPath, candidateInput);
  return relative(realBase, fullPath).replace(/\\/g, '/') || '.';
}

export function isProtectedGitPath(relPath) {
  const normalized = String(relPath ?? '').replace(/\\/g, '/');
  if (!normalized || normalized === '.') return false;
  return normalized.split('/').some((seg) => seg.toLowerCase() === '.git');
}

export function assertContainedWorkspaceLeafPath(baseDir, requestedPath, options) {
  const { realBase, candidate, reqIsAbs } = resolveContainedCandidate(baseDir, requestedPath, options);
  if (candidate === realBase) {
    return { realBase, fullPath: realBase };
  }
  const parentDir = dirname(candidate);
  const leafName = basename(candidate);
  const realParent = resolveRealpathUncached(parentDir, 0, options);
  if (realParent && (realParent === realBase || realParent.startsWith(realBase + sep))) {
    return { realBase, fullPath: join(realParent, leafName) };
  }
  if (reqIsAbs && resolveRealpathUncached(candidate, 0, options) === realBase) {
    return { realBase, fullPath: realBase };
  }
  throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'resolved symlink escapes workspace root');
}

function expandHomePath(p) {
  if (typeof p !== 'string') return '';
  const trimmed = p.trim();
  if (!trimmed) return '';
  if (trimmed === '~') return homedir();
  if (trimmed.startsWith('~/') || trimmed.startsWith('~\\')) {
    return join(homedir(), trimmed.slice(2));
  }
  return trimmed;
}

const SAFE_REALPATH_CACHE = new Map(); // abs -> { ts, value }
const SAFE_REALPATH_TTL_MS = 10_000;
const SAFE_REALPATH_MAX = 512;

function resolveRealpathUncached(p, depth = 0, options) {
  const expanded = options?.preserveWhitespace
    ? (typeof p === 'string' ? p : '')
    : expandHomePath(p);
  if (!expanded) return '';
  const abs = resolve(expanded);
  try {
    return realpathSync(abs);
  } catch (err) {
    if (err?.code === 'ELOOP') return '';
    // Walk up until the deepest existing ancestor (or dangling symlink) is resolved so non-existent
    // paths beneath an escaping symlink cannot bypass containment checks.
    const trailing = [];
    let cur = abs;
    while (true) {
      if (depth < 16) {
        try {
          if (lstatSync(cur).isSymbolicLink()) {
            const linkTarget = readlinkSync(cur);
            const nextBase = isAbsolute(linkTarget) ? linkTarget : resolve(dirname(cur), linkTarget);
            const nextPath = trailing.length > 0 ? join(nextBase, ...trailing) : nextBase;
            return resolveRealpathUncached(nextPath, depth + 1, options);
          }
        } catch {
          // Entry does not exist; keep walking up to parent.
        }
      }
      const parent = dirname(cur);
      if (parent === cur) return abs;
      trailing.unshift(basename(cur));
      cur = parent;
      try {
        const realAncestor = realpathSync(cur);
        return join(realAncestor, ...trailing);
      } catch (_ancestorMissing) {
        // Keep walking up until an existing ancestor directory is found.
      }
    }
  }
}

function safeRealpath(p) {
  const expanded = expandHomePath(p);
  if (!expanded) return '';
  const abs = resolve(expanded);
  const now = Date.now();
  const cached = SAFE_REALPATH_CACHE.get(abs);
  if (cached && (now - cached.ts) < SAFE_REALPATH_TTL_MS) {
    return cached.value;
  }
  const resolved = resolveRealpathUncached(abs) || abs;
  if (SAFE_REALPATH_CACHE.size >= SAFE_REALPATH_MAX) {
    const firstKey = SAFE_REALPATH_CACHE.keys().next().value;
    if (firstKey !== undefined) SAFE_REALPATH_CACHE.delete(firstKey);
  }
  SAFE_REALPATH_CACHE.set(abs, { ts: now, value: resolved });
  return resolved;
}

function parseIntClamped(raw, fallback, min, max) {
  const n = Number(raw);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, Math.round(n)));
}

function isFilesystemPath(value) {
  if (typeof value !== 'string') return false;
  const trimmed = value.trim();
  return /^(\/|~|[a-zA-Z]:[\\/]|\\\\)/.test(trimmed);
}

function isBareFilesystemRoot(value) {
  if (typeof value !== 'string') return false;
  const trimmed = value.trim();
  return trimmed === '/' || /^[a-zA-Z]:[\\/]*$/.test(trimmed) || /^\\\\[^\\]+\\[^\\]+[\\/]*$/.test(trimmed);
}

function isWithinRoot(target, root) {
  if (!target || !root) return false;
  if (target === root) return true;
  const prefix = root.endsWith(sep) ? root : `${root}${sep}`;
  return target.startsWith(prefix);
}

const POSIX_BLOCKED_SYSTEM_PREFIXES = [
  '/etc',
  '/private/etc',
  '/private/var',
  '/var',
  '/usr',
  '/bin',
  '/sbin',
  '/lib',
  '/lib64',
  '/proc',
  '/sys',
  '/dev',
  '/boot',
  '/System',
  '/Library',
  '/cores',
];

function isBlockedSystemBrowsePath(realTarget, homeReal, isLocalAndroid) {
  if (!realTarget) return true;
  if (realTarget === '/') return true;
  if (process.platform === 'win32' || /^[a-zA-Z]:[\\/]/.test(realTarget)) {
    const norm = realTarget.replace(/\//g, '\\').toLowerCase();
    if (/^c:\\*$/.test(norm)) return true;
    const winBlocked = [
      'c:\\windows',
      'c:\\program files',
      'c:\\program files (x86)',
      'c:\\programdata',
      'c:\\recovery',
      'c:\\$recycle.bin',
      'c:\\system volume information',
    ];
    return winBlocked.some((prefix) => norm === prefix || norm.startsWith(`${prefix}\\`));
  }
  if (!isLocalAndroid && realTarget !== homeReal && (realTarget === '/root' || realTarget.startsWith('/root/'))) {
    return true;
  }
  return POSIX_BLOCKED_SYSTEM_PREFIXES.some((prefix) => realTarget === prefix || realTarget.startsWith(`${prefix}/`));
}

export function isBrowseTargetPermitted(realTarget, allowedRoots, homeReal, isLocalAndroid = false) {
  if (!realTarget) return false;
  // Explicit user home or registered workspace roots always take precedence (e.g. macOS tmpdir under /private/var/folders in tests).
  if (allowedRoots.some((root) => isWithinRoot(realTarget, root))) {
    // Guard against macOS `/Volumes/Macintosh HD` symlink resolving to `/` or system directories!
    if (realTarget === '/') return false;
    const withinHome = Boolean(homeReal && homeReal !== '/' && isWithinRoot(realTarget, homeReal));
    if (
      !withinHome &&
      POSIX_BLOCKED_SYSTEM_PREFIXES.some((prefix) =>
        (realTarget === prefix || realTarget.startsWith(`${prefix}/`)) &&
        !allowedRoots.some(
          (r) => r !== '/' && r !== '/Volumes' && isWithinRoot(r, prefix) && isWithinRoot(realTarget, r),
        ),
      )
    ) {
      return false;
    }
    return true;
  }
  if (process.platform === 'win32' && /^[a-zA-Z]:[\\/]/.test(realTarget)) {
    return !isBlockedSystemBrowsePath(realTarget, homeReal, isLocalAndroid);
  }
  return false;
}

function normalizeExplicitWorkspace(w) {
  if (!w || typeof w !== 'object') return null;
  const id = String(w.workspaceId ?? w.id ?? '');
  const path = String(w.path ?? w.rootPath ?? w.cwd ?? '');
  if (!id && !path) return null;
  const sessionIds = Array.isArray(w.sessionIds) ? w.sessionIds.map(String) : [];
  const name = String(w.title ?? w.name ?? (basename(path) || path || id));
  return {
    id: id || path,
    workspaceId: id || undefined,
    name,
    title: name,
    path,
    rootPath: path,
    sessionIds,
    sessionCount: sessionIds.length,
    createdAt: w.createdAt ?? undefined,
    updatedAt: w.updatedAt ?? undefined,
    explicit: true,
    source: 'workspace-registry',
  };
}

/**
 * Authoritative snapshot of explicit DSH Workspaces + archived/pinned session sets.
 * Reads directly from `ctx.workspaceRegistry` when available (instant & exact),
 * falling back to `workspace/follow` baseline frame (`frame.value.items`).
 */
export async function readWorkspaceRegistrySnapshot(ctx, gateway, peer) {
  const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
  if (reg && typeof reg.list === 'function') {
    const items = reg.list()
      .map((ws) => normalizeExplicitWorkspace({
        workspaceId: String(ws.id),
        path: ws.path,
        title: ws.title,
        sessionIds: Array.isArray(ws.sessionIds) ? [...ws.sessionIds] : [],
        createdAt: ws.createdAt,
        updatedAt: ws.updatedAt,
      }))
      .filter(Boolean);
    return {
      workspaces: items,
      archivedSessionIds: Array.isArray(reg.archivedSessionIds) ? reg.archivedSessionIds.map(String) : [],
      pinnedSessionIds: Array.isArray(reg.pinnedSessionIds) ? reg.pinnedSessionIds.map(String) : [],
    };
  }
  if (gateway?.has('workspace/follow')) {
    const frame = await readFirstStreamFrame(gateway, 'workspace/follow', {}, peer).catch(() => null);
    const val = frame?.value && typeof frame.value === 'object' ? frame.value : frame;
    const rawList = Array.isArray(val?.items)
      ? val.items
      : (Array.isArray(val?.workspaces)
          ? val.workspaces
          : (Array.isArray(frame?.items) ? frame.items : (Array.isArray(frame) ? frame : [])));
    const workspaces = rawList.map(normalizeExplicitWorkspace).filter(Boolean);
    const archivedSessionIds = Array.isArray(val?.archivedSessionIds) ? val.archivedSessionIds.map(String) : [];
    const pinnedSessionIds = Array.isArray(val?.pinnedSessionIds) ? val.pinnedSessionIds.map(String) : [];
    return { workspaces, archivedSessionIds, pinnedSessionIds };
  }
  return { workspaces: [], archivedSessionIds: [], pinnedSessionIds: [] };
}

/**
 * Ensure a real explicit DSH Workspace exists for `dirPath` (reusing existing one by canonical path).
 */
export async function ensureExplicitWorkspaceForPath(ctx, gateway, dirPath, { title, peer } = {}) {
  const clean = typeof dirPath === 'string' ? dirPath.trim() : '';
  if (!clean) return null;
  const canonical = safeRealpath(clean);
  const snap = await readWorkspaceRegistrySnapshot(ctx, gateway, peer);
  const existing = snap.workspaces.find((w) => safeRealpath(w.path) === canonical || w.path === clean);
  if (existing) return existing;

  const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
  if (reg && typeof reg.create === 'function') {
    try {
      const created = await reg.create(canonical, title ? { title } : undefined);
      return normalizeExplicitWorkspace({
        workspaceId: String(created.id),
        path: created.path,
        title: created.title,
        sessionIds: Array.isArray(created.sessionIds) ? [...created.sessionIds] : [],
      });
    } catch (err) {
      logSuppressed(ctx?.logger, 'workspace', err, { detail: `workspaceRegistry.create failed for ${canonical}` });
    }
  }

  if (gateway?.has('workspace/create')) {
    try {
      const created = await gateway.call('workspace/create', {
        path: canonical,
        ...(title ? { title } : {}),
      }, { peer });
      return normalizeExplicitWorkspace(created?.workspace ?? created);
    } catch (err) {
      logSuppressed(ctx?.logger, 'workspace', err, { detail: `workspace/create RPC failed for ${canonical}` });
    }
  }
  return null;
}

async function fallbackBrowseDir(targetPath, { relativeTo = null, includeDotfiles = false } = {}) {
  const expanded = expandHomePath(targetPath);
  const dir = resolve(expanded || homedir());
  const relRoot = relativeTo ? safeRealpath(relativeTo) : null;
  const dirents = await readdir(dir, { withFileTypes: true });
  const entries = dirents
    .filter((d) => {
      if (d.name === '.git' || d.name === 'node_modules') return !includeDotfiles ? false : d.name !== '.git';
      return includeDotfiles ? true : !d.name.startsWith('.');
    })
    .map((d) => {
      const absPath = join(dir, d.name);
      const entryPath = relRoot ? relative(relRoot, absPath).replace(/\\/g, '/') : absPath;
      return {
        name: d.name,
        path: entryPath,
        kind: d.isDirectory() ? 'directory' : (d.isSymbolicLink() ? 'symlink' : 'file'),
      };
    })
    .sort((a, b) => (a.kind === 'directory' ? -1 : 1) - (b.kind === 'directory' ? -1 : 1) || a.name.localeCompare(b.name));
  const parent = dirname(dir);
  return { path: dir, parent: parent === dir ? null : parent, home: homedir(), entries, source: 'gbridge-fs-fallback' };
}

async function readFirstStreamFrame(gateway, endpoint, args, peer, timeoutMs = 1500) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const iterable = await gateway.openStream(endpoint, args, { signal: controller.signal, peer });
    for await (const frame of iterable) {
      controller.abort();
      return frame;
    }
    return null;
  } finally {
    clearTimeout(timer);
  }
}

function formatDiffHunksToPatch(file) {
  if (typeof file?.patch === 'string' && file.patch.length > 0) return file.patch;
  if (file?.binary) return 'Binary file changed';
  if (file?.oversized) return 'File exceeds diff preview size limit';
  const hunks = Array.isArray(file?.hunks) ? file.hunks : [];
  if (hunks.length === 0) return '';
  const lines = [];
  for (const h of hunks) {
    const oldStart = Number(h?.oldStart ?? 1);
    const oldLines = Number(h?.oldLines ?? 0);
    const newStart = Number(h?.newStart ?? 1);
    const newLines = Number(h?.newLines ?? 0);
    lines.push(`@@ -${oldStart},${oldLines} +${newStart},${newLines} @@`);
    if (Array.isArray(h?.lines)) {
      for (const l of h.lines) lines.push(String(l));
    }
  }
  return lines.join('\n');
}

function normalizeDiffFile(file) {
  if (!file || typeof file !== 'object') return null;
  const path = String(file.path ?? file.file ?? '');
  if (!path) return null;
  const patch = formatDiffHunksToPatch(file);
  let additions = Number(file.additions ?? file.added ?? 0);
  let deletions = Number(file.deletions ?? file.removed ?? 0);
  if (additions === 0 && deletions === 0 && patch) {
    for (const line of patch.split('\n')) {
      if (line.startsWith('+') && !line.startsWith('+++')) additions += 1;
      else if (line.startsWith('-') && !line.startsWith('---')) deletions += 1;
    }
  }
  return {
    path,
    previousPath: file.previousPath ?? null,
    status: String(file.status ?? 'modified'),
    binary: Boolean(file.binary),
    oversized: Boolean(file.oversized),
    untracked: Boolean(file.untracked),
    additions,
    deletions,
    hunks: Array.isArray(file.hunks) ? file.hunks : [],
    patch,
  };
}

function splitUnifiedGitDiffByFile(rawDiff) {
  const map = new Map();
  if (!rawDiff || typeof rawDiff !== 'string') return map;
  const sections = rawDiff.split(/(?=^diff --git )/m);
  for (const sec of sections) {
    if (!sec.startsWith('diff --git ')) continue;
    const nl = sec.indexOf('\n');
    const header = nl >= 0 ? sec.slice(0, nl) : sec;
    // Parse `diff --git a/<old> b/<new>` or quoted paths
    let fileKey = null;
    const plusMatch = /^\+\+\+\s+(?:b\/)?"?([^\n"]+)"?$/m.exec(sec);
    if (plusMatch && plusMatch[1] && plusMatch[1] !== '/dev/null') {
      fileKey = plusMatch[1].replace(/^b\//, '');
    } else {
      const minusMatch = /^---\s+(?:a\/)?"?([^\n"]+)"?$/m.exec(sec);
      if (minusMatch && minusMatch[1] && minusMatch[1] !== '/dev/null') {
        fileKey = minusMatch[1].replace(/^a\//, '');
      } else {
        const parts = header.slice('diff --git '.length).split(' b/');
        if (parts.length >= 2) fileKey = parts[parts.length - 1].replace(/^"|"$/g, '');
      }
    }
    if (fileKey) {
      const prev = map.get(fileKey);
      map.set(fileKey, prev ? `${prev}\n${sec}` : sec);
    }
  }
  return map;
}

async function runGitAsync(args, execOpts) {
  const { stdout } = await execFileAsync('git', args, execOpts);
  return typeof stdout === 'string' ? stdout : String(stdout ?? '');
}

export function hasGitMarkerUpward(startDir) {
  if (!startDir || typeof startDir !== 'string') return false;
  let cur = startDir;
  while (true) {
    if (existsSync(join(cur, '.git'))) return true;
    const parent = dirname(cur);
    if (!parent || parent === cur) return false;
    cur = parent;
  }
}

const EPHEMERAL_SCAN_IGNORED_DIRS = new Set(['.git', 'node_modules', '.registry']);
const EPHEMERAL_SCAN_IGNORED_FILES = new Set(['.DS_Store', 'Thumbs.db']);

/**
 * Safely collects regular files strictly contained inside an active ephemeral scratch directory.
 * Symlinks whose resolved targets escape `dirPath` are skipped.
 */
export async function listContainedScratchFiles(
  dirPath,
  { query = '', limit = 60, maxDepth = 6 } = {},
) {
  const realBase = resolveRealpathUncached(dirPath);
  if (!realBase || !existsSync(realBase)) return [];
  const qLower = String(query ?? '').trim().toLowerCase();
  const safeLimit = Math.max(1, Math.min(200, Number(limit) || 60));
  const safeMaxDepth = Math.max(1, Math.min(10, Number(maxDepth) || 6));
  const results = [];
  const visitedDirs = new Set([realBase]);

  const walk = async (curDir, relPrefix, depth) => {
    if (results.length >= safeLimit || depth > safeMaxDepth) return;
    let ents;
    try {
      ents = await readdir(curDir, { withFileTypes: true });
    } catch {
      return;
    }
    ents.sort((a, b) => a.name.localeCompare(b.name));
    for (const ent of ents) {
      if (results.length >= safeLimit) break;
      const name = ent.name;
      if (!name || EPHEMERAL_SCAN_IGNORED_FILES.has(name)) continue;
      const relPath = relPrefix ? `${relPrefix}/${name}` : name;
      let realTarget;
      try {
        realTarget = assertContainedWorkspacePath(realBase, relPath).fullPath;
      } catch {
        continue;
      }
      let st;
      try {
        st = await stat(realTarget);
      } catch {
        continue;
      }
      if (st.isDirectory()) {
        if (EPHEMERAL_SCAN_IGNORED_DIRS.has(name)) continue;
        if (visitedDirs.has(realTarget)) continue;
        visitedDirs.add(realTarget);
        await walk(realTarget, relPath, depth + 1);
      } else if (st.isFile()) {
        if (!qLower || relPath.toLowerCase().includes(qLower) || name.toLowerCase().includes(qLower)) {
          results.push({ path: relPath, name, kind: 'file', size: st.size });
        }
      }
    }
  };

  await walk(realBase, '', 0);
  return results;
}

export async function fallbackEphemeralScratchDiff(dirPath, scope = 'uncommitted') {
  if (scope === 'staged') {
    return { base: null, source: 'ephemeral-scratch', files: [] };
  }
  const realBase = resolveRealpathUncached(dirPath);
  if (!realBase || !existsSync(realBase)) {
    return { base: null, source: 'ephemeral-scratch', files: [] };
  }
  const listed = await listContainedScratchFiles(realBase, { limit: 80, maxDepth: 6 });
  const files = [];
  for (const item of listed) {
    let patch = '';
    let binary = false;
    let oversized = false;
    let additions = 0;
    try {
      assertContainedWorkspacePath(realBase, item.path);
      const { fullPath } = assertContainedWorkspaceLeafPath(realBase, item.path);
      const buf = await readRegularWorkspaceFileBounded(fullPath, MAX_DIFF_PREVIEW_BYTES);
      if (buf.includes(0)) {
        binary = true;
        patch = 'Binary file added';
      } else {
        const textStr = buf.toString('utf8');
        const textLines = textStr.length === 0 ? [] : textStr.split('\n');
        additions = textLines.length;
        const preview = textLines.slice(0, 120).map((l) => `+${l}`);
        if (textLines.length > 120) preview.push(`... (+${textLines.length - 120} more lines)`);
        patch = textLines.length === 0
          ? '@@ -0,0 +0,0 @@'
          : `@@ -0,0 +1,${textLines.length} @@\n${preview.join('\n')}`;
      }
    } catch (err) {
      if (err instanceof GbridgeError && err.code === 'gbridge/symlink_not_allowed') {
        patch = 'Symlink added';
      } else if (err instanceof GbridgeError && err.code === 'gbridge/file_too_large') {
        oversized = true;
        patch = 'File exceeds 64 KB preview limit';
      } else {
        continue;
      }
    }
    files.push({
      path: item.path,
      previousPath: null,
      status: 'added',
      binary,
      oversized,
      untracked: true,
      additions,
      deletions: 0,
      hunks: [],
      patch,
    });
  }
  return { base: null, source: 'ephemeral-scratch', files };
}

export async function fallbackGitDiff(dirPath, scope = 'uncommitted') {
  const dir = safeRealpath(dirPath);
  if (!dir || !existsSync(dir) || !hasGitMarkerUpward(dir)) return { base: null, source: 'git-cli', files: [] };
  const execOpts = { cwd: dir, encoding: 'utf8', timeout: 3500, maxBuffer: 8 * 1024 * 1024 };
  try {
    const inside = (await runGitAsync(['rev-parse', '--is-inside-work-tree'], execOpts)).trim();
    if (inside !== 'true') return { base: null, source: 'git-cli', files: [] };
  } catch {
    return { base: null, source: 'git-cli', files: [] };
  }
  let statusOut = '';
  try {
    statusOut = await runGitAsync(['-c', 'core.quotepath=false', 'status', '--porcelain=v1', '-uall'], execOpts);
  } catch {
    return { base: null, source: 'git-cli', files: [] };
  }

  // Run ONE batched async git diff instead of up to 80 blocking execFileSync calls (prevents Node event-loop freeze under PRoot!).
  let combinedDiffOut = '';
  try {
    if (scope === 'staged') {
      combinedDiffOut = await runGitAsync(['-c', 'core.quotepath=false', 'diff', '--cached'], execOpts);
    } else if (scope === 'unstaged') {
      combinedDiffOut = await runGitAsync(['-c', 'core.quotepath=false', 'diff'], execOpts);
    } else {
      try {
        combinedDiffOut = await runGitAsync(['-c', 'core.quotepath=false', 'diff', 'HEAD'], execOpts);
      } catch {
        const [stagedPart, unstagedPart] = await Promise.all([
          runGitAsync(['-c', 'core.quotepath=false', 'diff', '--cached'], execOpts).catch(() => ''),
          runGitAsync(['-c', 'core.quotepath=false', 'diff'], execOpts).catch(() => ''),
        ]);
        combinedDiffOut = [stagedPart, unstagedPart].filter(Boolean).join('\n');
      }
    }
  } catch (_gitDiffErr) {
    // Fallback to status-only file entries when git diff exits non-zero (e.g. unborn repo/timeout).
  }
  const diffByFile = splitUnifiedGitDiffByFile(combinedDiffOut);

  const files = [];
  const rawLines = statusOut.split('\n').filter((l) => l.length >= 4);
  for (const line of rawLines) {
    if (files.length >= 80) break;
    const xy = line.slice(0, 2);
    const x = xy[0];
    const y = xy[1];
    const untracked = xy === '??';
    if (scope === 'staged' && (untracked || x === ' ' || x === '?')) continue;
    if (scope === 'unstaged' && !untracked && y === ' ') continue;
    let filePath = line.slice(3).replace(/\r$/, '');
    let previousPath = null;
    if (filePath.includes(' -> ')) {
      const parts = filePath.split(' -> ');
      previousPath = parts[0].replace(/^"|"$/g, '');
      filePath = parts[parts.length - 1].replace(/^"|"$/g, '');
    } else {
      filePath = filePath.replace(/^"|"$/g, '');
    }
    const statusChar = scope === 'staged' ? x : (scope === 'unstaged' ? y : xy);
    let status = 'modified';
    if (untracked || statusChar.includes('A')) status = 'added';
    else if (statusChar.includes('D')) status = 'deleted';
    else if (statusChar.includes('R')) status = 'renamed';

    let patch = '';
    let binary = false;
    let oversized = false;
    let additions = 0;
    let deletions = 0;
    if (untracked) {
      try {
        const { fullPath } = assertContainedWorkspaceLeafPath(dir, filePath);
        const buf = await readRegularWorkspaceFileBounded(fullPath, MAX_DIFF_PREVIEW_BYTES);
        if (buf.includes(0)) {
          binary = true;
          patch = 'Binary file added';
        } else {
          const textLines = buf.toString('utf8').split('\n');
          additions = textLines.length;
          const preview = textLines.slice(0, 120).map((l) => `+${l}`);
          if (textLines.length > 120) preview.push(`... (+${textLines.length - 120} more lines)`);
          patch = `@@ -0,0 +1,${textLines.length} @@\n${preview.join('\n')}`;
        }
      } catch (err) {
        if (err instanceof GbridgeError && err.code === 'gbridge/symlink_not_allowed') {
          patch = 'Symlink added';
        } else if (err instanceof GbridgeError && err.code === 'gbridge/file_too_large') {
          oversized = true;
          patch = 'File exceeds 64 KB preview limit';
        }
        // Untracked file removed or unreadable mid-diff; emit status metadata without inline patch.
      }
    } else {
      const diffOut = diffByFile.get(filePath) ?? (previousPath ? diffByFile.get(previousPath) : '') ?? '';
      if (/Binary files .* differ/.test(diffOut)) {
        binary = true;
        patch = 'Binary file changed';
      } else if (diffOut) {
        const patchLines = diffOut.split('\n');
        const hunkStart = patchLines.findIndex((l) => l.startsWith('@@ '));
        const bodyLines = hunkStart >= 0 ? patchLines.slice(hunkStart) : patchLines;
        for (const pl of bodyLines) {
          if (pl.startsWith('+') && !pl.startsWith('+++')) additions += 1;
          else if (pl.startsWith('-') && !pl.startsWith('---')) deletions += 1;
        }
        patch = bodyLines.slice(0, 300).join('\n').trim();
      }
    }
    files.push({
      path: filePath,
      previousPath,
      status,
      binary,
      oversized,
      untracked,
      additions,
      deletions,
      hunks: [],
      patch,
    });
  }
  return { base: null, source: 'git-cli', files };
}

async function listRecentSessionIds(gateway, peer, limit = 8, ephemeralSessions = null) {
  if (!gateway?.has('session/list')) return [];
  const raw = await gateway.call('session/list', {}, { peer }).catch(() => null);
  const rawList = Array.isArray(raw)
    ? raw
    : (Array.isArray(raw?.items) ? raw.items : (Array.isArray(raw?.sessions) ? raw.sessions : []));
  const list = ephemeralSessions ? ephemeralSessions.filterRawSessions(rawList) : rawList;
  return list
    .filter((s) => !isEphemeralScratchPath(s?.cwd ?? s?.projections?.values?.workingDirectory ?? ''))
    .map((s) => ({
      id: String(s?.sessionId ?? s?.id ?? ''),
      updatedAt: Number(s?.updatedAt ?? s?.createdAt ?? 0),
    }))
    .filter((s) => s.id)
    .sort((a, b) => b.updatedAt - a.updatedAt)
    .slice(0, limit)
    .map((s) => s.id);
}

function resolveDefaultTimeZone(body) {
  const tz = body?.timeZone ?? body?.time_zone ?? body?.timezone;
  if (typeof tz === 'string' && tz.trim()) return tz.trim();
  try {
    const resolved = Intl.DateTimeFormat().resolvedOptions().timeZone;
    if (resolved && resolved.includes('/')) return resolved;
  } catch (_intlErr) {
    // Minimal ICU build without host TZ database; fall back to UTC.
  }
  return 'UTC';
}

function resolveScheduleTiming(body) {
  if (
    body?.timing &&
    typeof body.timing === 'object' &&
    !Array.isArray(body.timing) &&
    typeof body.timing.kind === 'string' &&
    body.timing.kind.trim()
  ) {
    return body.timing;
  }
  const tz = resolveDefaultTimeZone(body);
  if (body?.everySeconds != null || body?.every_seconds != null) {
    const secs = parseIntClamped(body.everySeconds ?? body.every_seconds, 60, 60, 31536000);
    return { kind: 'every', every_seconds: secs };
  }
  if (body?.afterSeconds != null || body?.after_seconds != null) {
    const secs = parseIntClamped(body.afterSeconds ?? body.after_seconds, 10, 10, 31536000);
    return { kind: 'after', after_seconds: secs };
  }
  if (typeof body?.dailyTime === 'string' && body.dailyTime.trim()) {
    return { kind: 'daily', daily: { time: body.dailyTime.trim(), time_zone: tz } };
  }
  const rawExpr = String(body?.cronExpr ?? body?.cron ?? body?.expression ?? '').trim();
  if (rawExpr) {
    return { kind: 'cron', cron: { expression: rawExpr, time_zone: tz } };
  }
  return undefined;
}

function resolveScheduleTarget(body) {
  if (body?.target && typeof body.target === 'object' && typeof body.target.kind === 'string') {
    return body.target;
  }
  if (typeof body?.sessionId === 'string' && body.sessionId.trim()) {
    return { kind: 'session', sessionId: body.sessionId.trim() };
  }
  const cwd = expandHomePath(String(body?.cwd ?? body?.workspacePath ?? ''));
  const agentPreset = typeof body?.agentPreset === 'string' && body.agentPreset.trim() ? body.agentPreset.trim() : undefined;
  if (cwd || agentPreset) {
    return {
      kind: 'new_once',
      create: {
        ...(cwd ? { cwd } : {}),
        ...(agentPreset ? { agentPreset } : {}),
      },
    };
  }
  return { kind: 'new_once' };
}

export function buildWorkspacesListData({ wsSnap = null, rawSessions = [], ephemeralSessions = null } = {}) {
  const safeSnap = wsSnap ?? { workspaces: [], archivedSessionIds: [], pinnedSessionIds: [] };
  const explicit = (safeSnap.workspaces ?? []).filter(
    (w) => !isEphemeralScratchPath(w?.rootPath ?? w?.path ?? ''),
  );
  const visibleSessions = ephemeralSessions ? ephemeralSessions.filterRawSessions(rawSessions) : rawSessions;
  // Deduplicate `safeRealpath` calls per unique path so 50 sessions sharing `/root/workspace`
  // trigger ONE `realpathSync` instead of 50 redundant container syscalls during `/bootstrap`!
  const realpathMemo = new Map();
  const cachedSafeRealpath = (p) => {
    if (typeof p !== 'string' || !p) return '';
    let hit = realpathMemo.get(p);
    if (hit === undefined) {
      hit = safeRealpath(p);
      realpathMemo.set(p, hit);
    }
    return hit;
  };
  const seenPaths = new Set(
    explicit
      .map((w) => cachedSafeRealpath(w.rootPath ?? w.path))
      .filter(Boolean),
  );

  const derived = [];
  if (Array.isArray(visibleSessions) && visibleSessions.length > 0) {
    const byCwd = new Map();
    for (const s of visibleSessions) {
      const cwd = s?.cwd ?? s?.projections?.values?.workingDirectory;
      if (typeof cwd !== 'string' || !cwd.trim() || isEphemeralScratchPath(cwd)) continue;
      const canon = cachedSafeRealpath(cwd);
      if (seenPaths.has(canon)) continue;
      const ts = Number(s?.updatedAt ?? 0);
      const sid = s?.sessionId ?? s?.id ?? null;
      const cur = byCwd.get(canon);
      if (!cur) {
        byCwd.set(canon, {
          id: cwd,
          name: basename(cwd) || cwd,
          title: basename(cwd) || cwd,
          path: cwd,
          rootPath: cwd,
          sessionIds: sid ? [sid] : [],
          sessionCount: 1,
          latestSessionId: sid,
          lastUsedAt: ts,
          explicit: false,
          source: 'sessions',
        });
      } else {
        cur.sessionCount += 1;
        if (sid) cur.sessionIds.push(sid);
        if (ts > cur.lastUsedAt) {
          cur.lastUsedAt = ts;
          if (sid) cur.latestSessionId = sid;
        }
      }
    }
    derived.push(...[...byCwd.values()].sort((a, b) => b.lastUsedAt - a.lastUsedAt));
  }

  const workspaces = [...explicit, ...derived];
  if (workspaces.length === 0) {
    const envDefault = process.env.GBRIDGE_DEFAULT_WORKSPACE?.trim();
    const home = homedir();
    const androidWs = join(home, 'workspace');
    const defaultPath = envDefault || (existsSync(androidWs) ? androidWs : home);
    workspaces.push({
      id: defaultPath,
      name: basename(defaultPath) || 'workspace',
      title: basename(defaultPath) || 'workspace',
      path: defaultPath,
      rootPath: defaultPath,
      sessionIds: [],
      sessionCount: 0,
      explicit: false,
      source: 'default-home',
    });
  }
  return {
    workspaces,
    archivedSessionIds: ephemeralSessions
      ? ephemeralSessions.filterSessionIdList(safeSnap.archivedSessionIds ?? [])
      : (safeSnap.archivedSessionIds ?? []),
    pinnedSessionIds: ephemeralSessions
      ? ephemeralSessions.filterSessionIdList(safeSnap.pinnedSessionIds ?? [])
      : (safeSnap.pinnedSessionIds ?? []),
  };
}

export function registerWorkspaceDomain(router, { ctx, gateway, hub = null, ephemeralSessions = null, phoneState = null, isLocalAndroid = false }) {
  const MAX_TRACKED_ENTRIES = 512;
  const terminalSessionMap = new Map();
  const jobSessionMap = new Map();
  const trackBounded = (map, key, val) => {
    if (!key) return;
    if (map.has(key)) map.delete(key);
    map.set(key, val);
    while (map.size > MAX_TRACKED_ENTRIES) {
      const oldest = map.keys().next().value;
      if (oldest === undefined) break;
      map.delete(oldest);
    }
  };

  ephemeralSessions?.addSessionCleanupHook?.(async (targetSids, { peer } = {}) => {
    for (const [termId, ownerSid] of [...terminalSessionMap.entries()]) {
      if (targetSids.has(ownerSid)) {
        terminalSessionMap.delete(termId);
        if (gateway?.has?.('terminal/close')) {
          await gateway.call('terminal/close', { agentId: ownerSid, id: termId }, { peer }).catch(() => {});
        }
      }
    }
    for (const [jobId, ownerSid] of [...jobSessionMap.entries()]) {
      if (targetSids.has(ownerSid)) {
        jobSessionMap.delete(jobId);
        if (gateway?.has?.('job/kill')) {
          await gateway.call('job/kill', { request: { sessionId: ownerSid, jobId } }, { peer }).catch(() => {});
        }
      }
    }
  });

  // ---------------- Workspaces & Files ----------------
  router.get('/workspaces', async (_req, res, { peer }) => {
    const [wsSnap, rawSessionsResp] = await Promise.all([
      readWorkspaceRegistrySnapshot(ctx, gateway, peer),
      gateway.has('session/list')
        ? gateway.call('session/list', {}, { peer }).catch(() => null)
        : null,
    ]);
    const rawSessions = Array.isArray(rawSessionsResp)
      ? rawSessionsResp
      : (Array.isArray(rawSessionsResp?.items)
          ? rawSessionsResp.items
          : (Array.isArray(rawSessionsResp?.sessions) ? rawSessionsResp.sessions : []));
    const data = buildWorkspacesListData({ wsSnap, rawSessions, ephemeralSessions });
    sendJson(res, 200, { v: 1, ...data });
  }, { domain: 'files' });

  router.post('/workspaces', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    const reqPath = expandHomePath(typeof body.path === 'string' ? body.path : '');
    const reqTitle = typeof body.title === 'string' && body.title.trim()
      ? body.title.trim()
      : (typeof body.name === 'string' && body.name.trim() ? body.name.trim() : undefined);
    const created = await gateway.call('workspace/create', {
      ...(reqPath ? { path: reqPath } : {}),
      ...(reqTitle ? { title: reqTitle } : {}),
    }, { peer });
    let norm = normalizeExplicitWorkspace(created?.workspace ?? created);
    // DSH workspace/create ignores custom `title`; immediately rename when a custom title was requested.
    if (norm?.workspaceId && reqTitle && norm.title !== reqTitle && gateway.has('workspace/rename')) {
      try {
        await gateway.call('workspace/rename', { workspaceId: norm.workspaceId, title: reqTitle }, { peer });
        norm = { ...norm, title: reqTitle, name: reqTitle };
      } catch (err) {
        logSuppressed(ctx?.logger, 'workspace', err, { detail: `workspace/rename failed for ${norm.workspaceId}` });
      }
    }

    // Optionally attach matching ungrouped sessions so they immediately appear grouped in Official WebUI!
    let attachedCount = 0;
    const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
    if (norm?.workspaceId && body.attachMatchingSessions !== false && reg && typeof reg.get === 'function' && gateway.has('session/list')) {
      const entity = reg.get(norm.workspaceId);
      if (entity && typeof entity.attachSession === 'function') {
        const rawSessions = await gateway.call('session/list', {}, { peer }).catch(() => null);
        const rawList = Array.isArray(rawSessions) ? rawSessions : (rawSessions?.items ?? rawSessions?.sessions ?? []);
        const sessions = ephemeralSessions ? ephemeralSessions.filterRawSessions(rawList) : rawList;
        const targetPath = safeRealpath(norm.path);
        for (const s of sessions) {
          const sid = s?.sessionId ?? s?.id;
          const scwd = s?.cwd ?? s?.projections?.values?.workingDirectory;
          if (!sid || !scwd) continue;
          if (safeRealpath(scwd) === targetPath) {
            try {
              await entity.attachSession(String(sid));
              attachedCount += 1;
            } catch (err) {
              logSuppressed(ctx?.logger, 'workspace', err, { level: 'debug', detail: `attachSession(${sid}) failed` });
            }
          }
        }
      }
    }
    sendJson(res, 201, { v: 1, workspace: norm ?? created, attachedCount });
  }, { domain: 'files' });

  router.post('/workspaces/organize-by-cwd', async (_req, res, { peer }) => {
    const rawSessions = gateway.has('session/list')
      ? await gateway.call('session/list', {}, { peer }).catch(() => [])
      : [];
    const rawList = Array.isArray(rawSessions) ? rawSessions : (rawSessions?.items ?? rawSessions?.sessions ?? []);
    const sessions = (ephemeralSessions ? ephemeralSessions.filterRawSessions(rawList) : rawList)
      .filter((s) => !isEphemeralScratchPath(s?.cwd ?? s?.projections?.values?.workingDirectory ?? ''));
    const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
    const createdWorkspaces = [];
    let attachedCount = 0;

    const byDir = new Map();
    for (const s of sessions) {
      const sid = s?.sessionId ?? s?.id;
      const scwd = s?.cwd ?? s?.projections?.values?.workingDirectory;
      if (!sid || typeof scwd !== 'string' || !scwd.trim()) continue;
      const canon = safeRealpath(scwd);
      if (!byDir.has(canon)) byDir.set(canon, { path: scwd, sids: [] });
      byDir.get(canon).sids.push(String(sid));
    }

    for (const [canon, info] of byDir.entries()) {
      const ws = await ensureExplicitWorkspaceForPath(ctx, gateway, canon, { peer });
      if (!ws?.workspaceId) continue;
      createdWorkspaces.push(ws);
      const entity = reg?.get?.(ws.workspaceId);
      if (entity && typeof entity.attachSession === 'function') {
        for (const sid of info.sids) {
          try {
            await entity.attachSession(sid);
            attachedCount += 1;
          } catch (err) {
            logSuppressed(ctx?.logger, 'workspace', err, { level: 'debug', detail: `organize attachSession(${sid}) failed` });
          }
        }
      }
    }
    sendJson(res, 200, {
      v: 1,
      workspacesCount: createdWorkspaces.length,
      attachedCount,
    });
  }, { domain: 'files' });

  router.post('/workspaces/:id/attach-session', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const sessionId = String(body.sessionId || '');
    if (!sessionId) throw new GbridgeError(400, 'gbridge/validation_error', 'sessionId is required');
    const reg = typeof ctx?.get === 'function' ? ctx.get('workspaceRegistry') : ctx?.workspaceRegistry;
    const entity = reg?.get?.(params.id);
    if (entity && typeof entity.attachSession === 'function') {
      await entity.attachSession(sessionId);
      sendJson(res, 200, { v: 1, workspaceId: params.id, sessionId, attached: true });
      return;
    }
    throw new GbridgeError(404, 'workspace/not_found', `workspace "${params.id}" not found`);
  }, { domain: 'files' });

  router.patch('/workspaces/:id', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const results = {};
    const nextTitle = typeof body.title === 'string' ? body.title : (typeof body.name === 'string' ? body.name : null);
    if (nextTitle !== null) {
      results.rename = await gateway.call('workspace/rename', {
        workspaceId: params.id,
        title: nextTitle,
      }, { peer });
    }
    const beforeWs = body.beforeWorkspaceId !== undefined ? body.beforeWorkspaceId : body.beforeId;
    if (typeof beforeWs === 'string' || beforeWs === null) {
      results.reorder = await gateway.call('workspace/insertBefore', {
        workspaceId: params.id,
        ...(beforeWs ? { beforeWorkspaceId: beforeWs } : {}),
      }, { peer });
    }
    sendJson(res, 200, { v: 1, results });
  }, { domain: 'files' });

  router.delete('/workspaces/:id', async (_req, res, { params, peer }) => {
    const result = await gateway.call('workspace/delete', { workspaceId: params.id }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'files' });

  async function collectAllowedBrowseRoots(peer) {
    const allowedRoots = [];
    const homeReal = safeRealpath(homedir());
    if (homeReal) allowedRoots.push(homeReal);
    if (isLocalAndroid) {
      const extraRoots = ['/sdcard', '/storage/emulated/0', process.env.DSH_IOS_DOCUMENTS].filter(Boolean);
      for (const mobileRoot of extraRoots) {
        if (existsSync(mobileRoot)) {
          const r = safeRealpath(mobileRoot);
          if (r) allowedRoots.push(r);
        }
      }
    } else if (process.platform === 'darwin') {
      if (existsSync('/Volumes')) {
        const r = safeRealpath('/Volumes');
        if (r) allowedRoots.push(r);
      }
    } else if (process.platform === 'linux') {
      for (const mountRoot of ['/mnt', '/media', '/run/media']) {
        if (existsSync(mountRoot)) {
          const r = safeRealpath(mountRoot);
          if (r) allowedRoots.push(r);
        }
      }
    }
    const snap = await readWorkspaceRegistrySnapshot(ctx, gateway, peer).catch(() => ({ workspaces: [] }));
    for (const w of snap.workspaces) {
      const wReal = safeRealpath(w.path);
      if (wReal) allowedRoots.push(wReal);
    }
    return { allowedRoots, homeReal };
  }

  async function assertAllowedBrowsePath(targetPath, peer) {
    const realTarget = resolveRealpathUncached(targetPath || homedir());
    if (!realTarget) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'directory path could not be resolved');
    }
    const { allowedRoots, homeReal } = await collectAllowedBrowseRoots(peer);
    if (!isBrowseTargetPermitted(realTarget, allowedRoots, homeReal, isLocalAndroid)) {
      throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'requested directory is outside allowed roots');
    }
    return { realTarget, allowedRoots, homeReal };
  }

  router.get('/fs/browse', async (_req, res, { searchParams, peer }) => {
    const rawPath = searchParams.get('path') || undefined;
    const expandedPath = rawPath ? expandHomePath(rawPath) : homedir();
    const { realTarget: safePath, allowedRoots, homeReal } = await assertAllowedBrowsePath(expandedPath, peer);
    const filterParent = (candidateParent, curDir) => {
      if (!candidateParent || candidateParent === curDir) return null;
      const parentReal = safeRealpath(candidateParent);
      return isBrowseTargetPermitted(parentReal, allowedRoots, homeReal, isLocalAndroid) ? candidateParent : null;
    };
    if (gateway.has('directoryPicker/list')) {
      try {
        const resData = await gateway.call('directoryPicker/list', { path: safePath }, { peer });
        if (Array.isArray(resData)) {
          const curDir = safePath;
          const parent = filterParent(dirname(curDir), curDir);
          sendJson(res, 200, {
            v: 1,
            path: curDir,
            parent,
            home: homedir(),
            entries: resData,
          });
          return;
        }
        if (resData && typeof resData === 'object') {
          const curDir = String(resData.path || safePath);
          const rawParent = resData.parent !== undefined ? resData.parent : dirname(curDir);
          const parent = filterParent(rawParent, curDir);
          const list = Array.isArray(resData.entries)
            ? resData.entries
            : (Array.isArray(resData.items) ? resData.items : []);
          sendJson(res, 200, {
            v: 1,
            path: curDir,
            parent,
            home: homedir(),
            entries: list,
          });
          return;
        }
      } catch (err) {
        if (err?.details?.upstreamCode !== 'directory-picker/unavailable') {
          // Fall back gracefully to direct filesystem browse when upstream fails
        }
      }
    }
    const fallback = await fallbackBrowseDir(safePath);
    fallback.parent = filterParent(fallback.parent, fallback.path);
    sendJson(res, 200, { v: 1, ...fallback });
  }, { domain: 'files' });

  router.post('/fs/mkdir', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    if (body.path !== undefined && body.path !== null && typeof body.path !== 'string') {
      throw new GbridgeError(400, 'gbridge/validation_error', 'path must be a string');
    }
    const basePath = expandHomePath(body.path || homedir());
    const { realTarget: safeBasePath } = await assertAllowedBrowsePath(basePath, peer);
    const childName = typeof body.name === 'string' ? body.name.trim() : '';
    if (childName && (childName.includes('/') || childName.includes('\\') || childName === '..' || childName === '.')) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'directory name cannot contain path separators or traversal segments');
    }
    const fullTarget = childName
      ? assertContainedWorkspacePath(safeBasePath, childName).fullPath
      : safeBasePath;
    if (gateway.has('directoryPicker/createDirectory')) {
      try {
        const result = await gateway.call('directoryPicker/createDirectory', {
          path: safeBasePath,
          ...(childName ? { name: childName } : {}),
        }, { peer });
        sendJson(res, 201, { v: 1, path: fullTarget, result });
        return;
      } catch (err) {
        logSuppressed(ctx?.logger, 'workspace', err, { detail: `directoryPicker/createDirectory failed for ${fullTarget}, falling back to mkdirSync` });
      }
    }
    await mkdir(fullTarget, { recursive: true });
    sendJson(res, 201, { v: 1, path: fullTarget, created: true });
  }, { domain: 'files' });

  async function resolveWorkspaceScope(idParam, querySessionId, peer) {
    if (ephemeralSessions) {
      const ephemRec =
        ephemeralSessions.resolveActiveSessionRecord?.(idParam) ||
        (querySessionId ? ephemeralSessions.resolveActiveSessionRecord?.(querySessionId) : null);
      if (ephemRec) {
        const wdState = ephemeralSessions.ensureWorkDir?.(ephemRec.sessionId);
        if (wdState?.expired) {
          throw new GbridgeError(410, 'gbridge/ephemeral_expired', '临时聊天工作区已过期或已清理');
        }
        return {
          sid: ephemRec.sessionId,
          dirPath: wdState?.workDir || ephemRec.workDir,
          isEphemeral: true,
        };
      }
      if (
        ephemeralSessions.wasPurged?.(idParam) ||
        ephemeralSessions.inFlightPurges?.has?.(idParam) ||
        (querySessionId &&
          (ephemeralSessions.wasPurged?.(querySessionId) ||
            ephemeralSessions.inFlightPurges?.has?.(querySessionId)))
      ) {
        throw new GbridgeError(410, 'gbridge/ephemeral_expired', '临时聊天工作区已过期或已清理');
      }
    }
    let sid = querySessionId || null;
    const requestedPath = isFilesystemPath(idParam) ? expandHomePath(idParam) : null;
    const requestedReal = requestedPath ? resolveRealpathUncached(requestedPath) : null;
    if (requestedReal && isBareFilesystemRoot(requestedReal)) {
      return { sid: null, dirPath: null };
    }
    let dirPath = null;
    const snap = await readWorkspaceRegistrySnapshot(ctx, gateway, peer).catch(() => ({ workspaces: [] }));
    // Prioritize explicit workspace ID or explicit filesystem path over ambient querySessionId
    // so browsing Workspace B while Session A is active never resolves back to Workspace A!
    const matched =
      snap.workspaces.find((w) => w.id === idParam || w.workspaceId === idParam) ||
      (requestedReal ? snap.workspaces.find((w) => safeRealpath(w.path) === requestedReal) : null) ||
      (!requestedReal && sid ? snap.workspaces.find((w) => Array.isArray(w.sessionIds) && w.sessionIds.includes(sid)) : null) ||
      snap.workspaces.find((w) => Array.isArray(w.sessionIds) && w.sessionIds.includes(idParam));
    if (matched) {
      if (matched.path) dirPath = matched.path;
      const wsSessions = Array.isArray(matched.sessionIds) ? matched.sessionIds : [];
      if (sid && !wsSessions.includes(sid)) {
        // querySessionId belongs to a different workspace — bind to a session inside `matched` instead.
        sid = wsSessions.length > 0 ? wsSessions[wsSessions.length - 1] : null;
      } else if (!sid && wsSessions.length > 0) {
        sid = wsSessions.includes(idParam) ? idParam : wsSessions[wsSessions.length - 1];
      }
    } else if (requestedReal) {
      // Security confinement: only permit explicit path-based scope if inside a registered workspace or user's $HOME (never `/` or `C:\` root!).
      const homeReal = safeRealpath(homedir());
      const insideRegistered = snap.workspaces.some((w) => {
        const wReal = safeRealpath(w.path);
        return wReal && isWithinRoot(requestedReal, wReal);
      });
      const insideHome = homeReal && isWithinRoot(requestedReal, homeReal);
      if (insideRegistered || insideHome) {
        dirPath = requestedReal;
      }
    }
    return { sid, dirPath };
  }

  router.get('/workspaces/:id/files/tree', async (_req, res, { params, searchParams, peer }) => {
    const rawRel = searchParams.get('path');
    const { sid, dirPath, isEphemeral } = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
    const rpcPath = resolveContainedRpcPath(dirPath, rawRel, { allowEmptyDot: true });
    // DSH 0.2.2-rc.5 `workspaceFileScopeId` ONLY resolves a SessionId (never `ws-...` WorkspaceId or filesystem path).
    // For active ephemeral sessions, browse directly from the verified contained scratch `dirPath`
    // so an unpersisted/unloaded DSH session can never fall back to the default persistent workspace root.
    const scopeId = sid || (!isFilesystemPath(params.id) && !params.id.startsWith('ws-') ? params.id : null);
    if (!isEphemeral && scopeId && gateway.has('workspaceFiles/list')) {
      try {
        const entries = await gateway.call('workspaceFiles/list', {
          workspaceFileScopeId: scopeId,
          workspaceId: params.id,
          path: rpcPath,
        }, { peer });
        sendJson(res, 200, { v: 1, entries });
        return;
      } catch (err) {
        if (!dirPath) throw err;
      }
    }
    if (!dirPath) {
      throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'requested workspace path is outside allowed roots');
    }
    const { realBase, fullPath: targetDir } = assertContainedWorkspacePath(dirPath, rpcPath);
    sendJson(res, 200, {
      v: 1,
      entries: await fallbackBrowseDir(targetDir, { relativeTo: realBase, includeDotfiles: true }),
    });
  }, { domain: 'files' });

  router.get('/workspaces/:id/files/search', async (req, res, { params, searchParams, peer }) => {
    const q = searchParams.get('q');
    const regex = searchParams.get('regex');
    const caseSensitive = searchParams.get('caseSensitive');
    const globs = searchParams.getAll('glob');
    const maxResults = searchParams.get('maxResults');
    const subPath = searchParams.get('path');
    const abortController = new AbortController();
    const abortSearch = () => {
      if (!res.writableEnded && !abortController.signal.aborted) {
        abortController.abort();
      }
    };
    const onReqClose = () => {
      if (!res.writableEnded && (!req.complete || req.destroyed || req.aborted)) {
        abortSearch();
      }
    };
    const onSocketClose = () => {
      if (!res.writableEnded) {
        abortSearch();
      }
    };
    if (req?.aborted || req?.destroyed || res?.destroyed) {
      abortSearch();
    }
    req?.on?.('aborted', abortSearch);
    req?.on?.('close', onReqClose);
    res?.on?.('close', abortSearch);
    req?.socket?.on?.('close', onSocketClose);
    try {
      const { dirPath } = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
      if (abortController.signal.aborted) return;
      if (!dirPath) {
        throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'requested workspace path is outside allowed roots');
      }
      // Enforce workspace containment before handing off to the search engine.
      const { realBase } = assertContainedWorkspacePath(dirPath, subPath);
      const result = await searchWorkspaceContent(realBase, {
        q,
        regex,
        caseSensitive,
        glob: globs.length > 0 ? globs : undefined,
        maxResults,
        path: subPath,
        signal: abortController.signal,
      });
      if (abortController.signal.aborted || res.writableEnded || res.destroyed) return;
      sendJson(res, 200, {
        v: 1,
        ...result,
      });
    } catch (err) {
      if (err?.code === 'gbridge/search_aborted' && (abortController.signal.aborted || res.writableEnded || res.destroyed)) {
        return;
      }
      throw err;
    } finally {
      req?.off?.('aborted', abortSearch);
      req?.off?.('close', onReqClose);
      res?.off?.('close', abortSearch);
      req?.socket?.off?.('close', onSocketClose);
    }
  }, { domain: 'files' });

  router.get('/workspaces/:id/files/read', async (_req, res, { params, searchParams, peer }) => {
    const path = searchParams.get('path');
    if (!path) throw new GbridgeError(400, 'gbridge/validation_error', 'query param path is required');
    const binary = searchParams.get('binary') === 'true';
    const offset = parseIntClamped(searchParams.get('offset') ?? 1, 1, 1, 1000000);
    const limit = parseIntClamped(searchParams.get('limit') ?? 400, 400, 1, 5000);
    const { sid, dirPath, isEphemeral } = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
    const rpcPath = resolveContainedRpcPath(dirPath, path, { allowEmptyDot: false });
    const scopeId = sid || (!isFilesystemPath(params.id) && !params.id.startsWith('ws-') ? params.id : null);
    const ep = binary && gateway.has('workspaceFiles/readBytes') ? 'workspaceFiles/readBytes' : 'workspaceFiles/read';
    if (!isEphemeral && scopeId && gateway.has(ep)) {
      try {
        const rpcArgs = ep === 'workspaceFiles/readBytes'
          ? {
              workspaceFileScopeId: scopeId,
              workspaceId: params.id,
              path: rpcPath,
              options: {},
            }
          : {
              workspaceFileScopeId: scopeId,
              workspaceId: params.id,
              path: rpcPath,
              range: { offset, limit },
            };
        const data = await gateway.call(ep, rpcArgs, { peer });
        const rawBytes = (Buffer.isBuffer(data) || data instanceof Uint8Array)
          ? data
          : ((Buffer.isBuffer(data?.data) || data?.data instanceof Uint8Array) ? data.data : null);
        if (binary && rawBytes) {
          sendBinary(res, 200, rawBytes, data?.mimeType || 'application/octet-stream');
          return;
        }
        sendJson(res, 200, { v: 1, file: data });
        return;
      } catch (err) {
        if (!dirPath) throw err;
      }
    }
    if (!dirPath) {
      throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'requested workspace path is outside allowed roots');
    }
    const trimmedPath = typeof path === 'string' ? path.trim() : '';
    const localPathInput = process.platform === 'win32' ? trimmedPath : trimmedPath.replace(/\\/g, '/');
    const { realBase, fullPath } = assertContainedWorkspaceLeafPath(dirPath, localPathInput);
    if (binary) {
      const rawBytes = await readRegularWorkspaceFileBounded(fullPath, MAX_BINARY_READ_BYTES, {
        tooLargeMessage: 'binary file exceeds 16MB preview cap',
      });
      sendBinary(res, 200, rawBytes);
      return;
    }
    const relPathClean = relative(realBase, fullPath).replace(/\\/g, '/');
    let smallRead = null;
    try {
      smallRead = await readRegularWorkspaceFileBounded(fullPath, MAX_SMALL_TEXT_READ_BYTES, {
        withStat: true,
        tooLargeMessage: 'text file exceeds 2MB inline read cap',
      });
    } catch (err) {
      if (!(err instanceof GbridgeError && err.code === 'gbridge/file_too_large')) {
        throw err;
      }
      if (Number(err?.details?.size) > MAX_STREAMED_TEXT_READ_BYTES) {
        throw new GbridgeError(413, 'gbridge/file_too_large', 'file exceeds 64MB streamed preview cap');
      }
    }
    if (!smallRead) {
      // Probe first 4KB via fd-level O_NOFOLLOW bounded read before streaming line window!
      const { buffer: probeBuf, stat: probeStat } = await readRegularWorkspaceFileBounded(
        fullPath,
        LARGE_FILE_PROBE_BYTES,
        { rejectIfExceeds: false, withStat: true },
      );
      if (probeStat.size > MAX_STREAMED_TEXT_READ_BYTES) {
        throw new GbridgeError(413, 'gbridge/file_too_large', 'file exceeds 64MB streamed preview cap');
      }
      const isUtf16Le = probeBuf.length >= 2 && probeBuf[0] === 0xff && probeBuf[1] === 0xfe;
      const isUtf16Be = probeBuf.length >= 2 && probeBuf[0] === 0xfe && probeBuf[1] === 0xff;
      if (!isUtf16Le && !isUtf16Be && probeBuf.includes(0)) {
        sendJson(res, 200, {
          v: 1,
          file: {
            path: relPathClean,
            binary: true,
            bytes: probeStat.size,
            text: '',
            lines: 0,
            totalLines: 0,
            offset,
            limit,
            eof: true,
          },
        });
        return;
      }
      const encoding = isUtf16Be ? 'utf16be' : (isUtf16Le ? 'utf16le' : 'utf8');
      const streamed = await readRegularWorkspaceFileWindow(fullPath, {
        encoding,
        offset,
        limit,
        maxFileBytes: MAX_STREAMED_TEXT_READ_BYTES,
        maxLineChars: MAX_STREAMED_LINE_CHARS,
        maxWindowChars: MAX_STREAMED_WINDOW_CHARS,
      });
      sendJson(res, 200, {
        v: 1,
        file: {
          path: relPathClean,
          bytes: streamed.stat.size,
          mtimeMs: streamed.stat.mtimeMs,
          text: streamed.text,
          lines: streamed.lines,
          offset,
          limit,
          eof: streamed.eof,
          truncated: streamed.truncated,
        },
      });
      return;
    }
    const { buffer: rawBuf, stat: st } = smallRead;
    const isUtf16Le = rawBuf.length >= 2 && rawBuf[0] === 0xff && rawBuf[1] === 0xfe;
    const isUtf16Be = rawBuf.length >= 2 && rawBuf[0] === 0xfe && rawBuf[1] === 0xff;
    const sample = rawBuf.subarray(0, Math.min(rawBuf.length, 8192));
    if (!isUtf16Le && !isUtf16Be && sample.includes(0)) {
      sendJson(res, 200, {
        v: 1,
        file: {
          path: relPathClean,
          binary: true,
          bytes: st.size,
          mtimeMs: st.mtimeMs,
          text: '',
          lines: 0,
          totalLines: 0,
          offset,
          limit,
          eof: true,
        },
      });
      return;
    }
    let decodedText;
    if (isUtf16Le) {
      decodedText = rawBuf.subarray(2).toString('utf16le');
    } else if (isUtf16Be) {
      const evenBodyLen = (rawBuf.length - 2) & ~1;
      const swapped = Buffer.from(rawBuf.subarray(2, 2 + evenBodyLen));
      if (swapped.length > 0) swapped.swap16();
      decodedText = swapped.toString('utf16le');
    } else {
      decodedText = rawBuf.toString('utf8').replace(/^\uFEFF/, '');
    }
    const allLines = decodedText.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');
    const slice = allLines.slice(offset - 1, offset - 1 + limit);
    const eof = (offset - 1 + limit) >= allLines.length;
    sendJson(res, 200, {
      v: 1,
      file: {
        path: relPathClean,
        bytes: st.size,
        mtimeMs: st.mtimeMs,
        text: slice.join('\n'),
        lines: slice.length,
        totalLines: allLines.length,
        offset,
        limit,
        eof,
      },
    });
  }, { domain: 'files' });

  // ---------------- Pocket IDE: Atomic File Write & Mutations ----------------
  function assertNotProtectedGitInternal(realBase, fullPath) {
    const rel = relative(realBase, fullPath).replace(/\\/g, '/');
    if (!rel || rel === '.') {
      throw new GbridgeError(400, 'gbridge/protected_path', 'cannot overwrite or delete workspace root directory');
    }
    if (isProtectedGitPath(rel)) {
      throw new GbridgeError(403, 'gbridge/protected_path', 'direct mutation of .git internals is forbidden');
    }
    return rel;
  }

  router.put('/workspaces/:id/files/content', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req, 16 * 1024 * 1024);
    const reqPath = String(body.path ?? searchParams.get('path') ?? '').trim();
    if (!reqPath) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'file path is required');
    }
    if (typeof body.content !== 'string') {
      throw new GbridgeError(400, 'gbridge/validation_error', 'string content is required');
    }
    const { dirPath } = await resolveWorkspaceScope(params.id, body.sessionId || searchParams.get('sessionId'), peer);
    if (!dirPath) {
      throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'requested workspace path is outside allowed roots');
    }
    const { realBase, fullPath: resolvedFullPath } = assertContainedWorkspacePath(dirPath, reqPath);
    assertNotProtectedGitInternal(realBase, resolvedFullPath);
    const { fullPath } = assertContainedWorkspaceLeafPath(dirPath, reqPath);
    const relPathClean = assertNotProtectedGitInternal(realBase, fullPath);
    if (body.expectedMtimeMs != null && Number.isFinite(Number(body.expectedMtimeMs))) {
      try {
        const curSt = await lstat(fullPath);
        if (curSt.isSymbolicLink()) {
          throw new GbridgeError(403, 'gbridge/symlink_not_allowed', 'refusing to write through symbolic link');
        }
        if (Math.abs(curSt.mtimeMs - Number(body.expectedMtimeMs)) > 50) {
          throw new GbridgeError(409, 'gbridge/file_conflict', 'file was modified on disk since it was opened', {
            details: { currentMtimeMs: curSt.mtimeMs },
          });
        }
      } catch (err) {
        if (err instanceof GbridgeError) throw err;
      }
    }
    const buf = body.encoding === 'base64'
      ? Buffer.from(body.content, 'base64')
      : Buffer.from(body.content, 'utf8');
    const nextSt = await atomicWriteContainedFile(realBase, fullPath, buf, {
      createParents: body.createParents !== false,
    });
    sendJson(res, 200, {
      v: 1,
      saved: true,
      path: relPathClean,
      bytes: nextSt.size,
      mtimeMs: nextSt.mtimeMs,
    });
  }, { domain: 'files' });

  router.post('/workspaces/:id/files/mutate', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req, 8 * 1024 * 1024);
    const action = String(body.action ?? '').trim().toLowerCase();
    const reqPath = String(body.path ?? '').trim();
    if (!action || !reqPath) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'action and path are required');
    }
    const { dirPath } = await resolveWorkspaceScope(params.id, body.sessionId || searchParams.get('sessionId'), peer);
    if (!dirPath) {
      throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'requested workspace path is outside allowed roots');
    }
    const useLeafOnly = action === 'delete' || action === 'rename';
    if (!useLeafOnly) {
      const { realBase: resolvedBase, fullPath: resolvedFullPath } = assertContainedWorkspacePath(dirPath, reqPath);
      assertNotProtectedGitInternal(resolvedBase, resolvedFullPath);
    }
    const { realBase, fullPath } = assertContainedWorkspaceLeafPath(dirPath, reqPath);
    const relPathClean = assertNotProtectedGitInternal(realBase, fullPath);

    if (action === 'create') {
      let existingStat = null;
      try {
        existingStat = await lstat(fullPath);
      } catch (err) {
        if (err?.code !== 'ENOENT') throw err;
      }
      if (existingStat) {
        if (!body.overwrite) {
          throw new GbridgeError(409, 'gbridge/file_exists', `path already exists: ${relPathClean}`);
        }
        if (existingStat.isSymbolicLink()) {
          throw new GbridgeError(403, 'gbridge/symlink_not_allowed', 'refusing to overwrite symbolic link');
        }
      }
      const initial = typeof body.content === 'string' ? Buffer.from(body.content, 'utf8') : Buffer.alloc(0);
      const st = await atomicWriteContainedFile(realBase, fullPath, initial, { createParents: true });
      sendJson(res, 201, { v: 1, action, path: relPathClean, bytes: st.size, mtimeMs: st.mtimeMs });
      return;
    }
    if (action === 'mkdir') {
      try {
        const existingStat = await lstat(fullPath);
        if (existingStat.isSymbolicLink()) {
          throw new GbridgeError(403, 'gbridge/symlink_not_allowed', 'refusing to mkdir on symbolic link');
        }
      } catch (err) {
        if (err instanceof GbridgeError) throw err;
        if (err?.code !== 'ENOENT') throw err;
      }
      await mkdir(fullPath, { recursive: true });
      const realCreated = await realpath(fullPath);
      const realParentDir = await realpath(dirname(fullPath));
      if (!isWithinRoot(realCreated, realBase) || !isWithinRoot(realParentDir, realBase)) {
        throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'created directory escapes workspace root');
      }
      SAFE_REALPATH_CACHE.clear();
      sendJson(res, 201, { v: 1, action, path: relPathClean, created: true });
      return;
    }
    if (action === 'rename') {
      const rawNewPath = String(body.newPath ?? '').trim();
      if (!rawNewPath) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'newPath is required for rename');
      }
      const { fullPath: destFull } = assertContainedWorkspaceLeafPath(dirPath, rawNewPath);
      const destRelClean = assertNotProtectedGitInternal(realBase, destFull);
      if (fullPath === destFull) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'source and destination paths must be different');
      }
      if (destFull.startsWith(fullPath + sep)) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'cannot rename path into a subdirectory of itself');
      }
      try {
        await lstat(fullPath);
      } catch (err) {
        if (err?.code === 'ENOENT') {
          throw new GbridgeError(404, 'gbridge/file_not_found', `source path not found: ${relPathClean}`);
        }
        throw err;
      }
      if (!body.overwrite) {
        let destExists = false;
        try {
          await lstat(destFull);
          destExists = true;
        } catch (err) {
          if (err?.code !== 'ENOENT') throw err;
        }
        if (destExists) {
          throw new GbridgeError(409, 'gbridge/file_exists', `destination already exists: ${destRelClean}`);
        }
      }
      const destParent = dirname(destFull);
      await mkdir(destParent, { recursive: true });
      const realDestParent = await realpath(destParent);
      if (!isWithinRoot(realDestParent, realBase)) {
        throw new GbridgeError(403, 'gbridge/path_outside_workspace', 'destination parent directory escapes workspace root');
      }
      const verifiedDestFull = join(realDestParent, basename(destFull));
      assertNotProtectedGitInternal(realBase, verifiedDestFull);
      await rename(fullPath, verifiedDestFull);
      SAFE_REALPATH_CACHE.clear();
      sendJson(res, 200, { v: 1, action, path: relPathClean, newPath: destRelClean, renamed: true });
      return;
    }
    if (action === 'delete') {
      let targetStat;
      try {
        targetStat = await lstat(fullPath);
      } catch (err) {
        if (err?.code === 'ENOENT') {
          sendJson(res, 200, { v: 1, action, path: relPathClean, deleted: false });
          return;
        }
        throw err;
      }
      if (targetStat.isSymbolicLink()) {
        await unlink(fullPath);
      } else {
        await rm(fullPath, { recursive: Boolean(body.recursive ?? true), force: false });
      }
      SAFE_REALPATH_CACHE.clear();
      sendJson(res, 200, { v: 1, action, path: relPathClean, deleted: true });
      return;
    }
    throw new GbridgeError(400, 'gbridge/validation_error', `unsupported file action: ${action}`);
  }, { domain: 'files' });

  router.get('/workspaces/:id/files/archive/list', async (_req, res, { params, searchParams, peer }) => {
    const path = searchParams.get('path');
    if (!path) throw new GbridgeError(400, 'gbridge/validation_error', 'query param path is required');
    const maxEntries = parseIntClamped(searchParams.get('maxEntries') ?? 2000, 2000, 1, 5000);
    const { dirPath } = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
    if (!dirPath) {
      throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'requested workspace path is outside allowed roots');
    }
    const { realBase, fullPath } = assertContainedWorkspacePath(dirPath, path);
    let st;
    try {
      st = await stat(fullPath);
    } catch (err) {
      if (err?.code === 'ENOENT') throw new GbridgeError(404, 'gbridge/file_not_found', 'requested archive does not exist');
      throw err;
    }
    if (!st.isFile()) throw new GbridgeError(400, 'gbridge/not_a_regular_file', 'requested path is not a regular file');
    try {
      const { listArchiveFile } = await loadArchiveInspector();
      const archive = await listArchiveFile(fullPath, { maxEntries });
      sendJson(res, 200, {
        v: 1,
        path: relative(realBase, fullPath).replace(/\\/g, '/'),
        archive,
      });
    } catch (err) {
      const status = typeof err?.status === 'number' ? err.status : 422;
      throw new GbridgeError(status, 'gbridge/archive_inspect_failed', err?.message || 'failed to inspect archive');
    }
  }, { domain: 'files' });

  router.get('/workspaces/:id/files/archive/entry', async (_req, res, { params, searchParams, peer }) => {
    const path = searchParams.get('path');
    const entry = searchParams.get('entry');
    if (!path || !entry) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'query params path and entry are required');
    }
    const { dirPath } = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
    if (!dirPath) {
      throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'requested workspace path is outside allowed roots');
    }
    const { fullPath } = assertContainedWorkspacePath(dirPath, path);
    try {
      const { readArchiveEntry } = await loadArchiveInspector();
      const extracted = await readArchiveEntry(fullPath, entry, { maxBytes: 8 * 1024 * 1024 });
      sendBinary(res, 200, extracted.bytes, 'application/octet-stream');
    } catch (err) {
      const status = typeof err?.status === 'number' ? err.status : 422;
      throw new GbridgeError(status, 'gbridge/archive_extract_failed', err?.message || 'failed to extract archive entry');
    }
  }, { domain: 'files' });

  router.get('/workspaces/:id/files/changes', async (_req, res, { params, searchParams, peer }) => {
    const requestedScope = searchParams.get('scope');
    const validScope = ['uncommitted', 'unstaged', 'staged'].includes(requestedScope) ? requestedScope : 'uncommitted';
    const resolved = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
    const sid = resolved.sid;
    const dirPath = resolved.dirPath;
    const isEphemeral = resolved.isEphemeral === true;

    if (isEphemeral && dirPath && existsSync(dirPath)) {
      const changes = hasGitMarkerUpward(dirPath)
        ? await fallbackGitDiff(dirPath, validScope)
        : await fallbackEphemeralScratchDiff(dirPath, validScope);
      sendJson(res, 200, { v: 1, changes });
      return;
    }

    if (sid && gateway.has('forgePanel/localDiff')) {
      try {
        const diff = await gateway.call('forgePanel/localDiff', {
          sessionId: sid,
          scope: { kind: validScope },
        }, { peer });
        if (diff && typeof diff === 'object' && Array.isArray(diff.files)) {
          const files = diff.files.map(normalizeDiffFile).filter(Boolean);
          sendJson(res, 200, { v: 1, changes: { ...diff, source: 'forge-local-diff', files } });
          return;
        }
      } catch (err) {
        logSuppressed(ctx?.logger, 'workspace', err, { level: 'debug', detail: `forgePanel/localDiff failed for ${sid}, falling back to git CLI` });
      }
    }

    if (dirPath && existsSync(dirPath)) {
      const gitDiff = await fallbackGitDiff(dirPath, validScope);
      sendJson(res, 200, { v: 1, changes: gitDiff });
      return;
    }

    if (sid && gateway.has('workspaceFiles/changes')) {
      const frame = await readFirstStreamFrame(gateway, 'workspaceFiles/changes', {
        workspaceFileScopeId: sid,
        workspaceId: params.id,
        path: '',
      }, peer).catch(() => null);
      sendJson(res, 200, { v: 1, changes: frame ?? { base: null, files: [] } });
      return;
    }
    sendJson(res, 200, { v: 1, changes: { base: null, files: [] } });
  }, { domain: 'files' });

  router.post('/workspaces/:id/files/office-preview', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req);
    if (body.path !== undefined && body.path !== null && typeof body.path !== 'string') {
      throw new GbridgeError(400, 'gbridge/validation_error', 'path must be a string');
    }
    if (body.filePath !== undefined && body.filePath !== null && typeof body.filePath !== 'string') {
      throw new GbridgeError(400, 'gbridge/validation_error', 'filePath must be a string');
    }
    const reqSessionId = typeof body.sessionId === 'string' && body.sessionId.trim()
      ? body.sessionId.trim()
      : searchParams.get('sessionId');
    const { sid, dirPath } = await resolveWorkspaceScope(params.id, reqSessionId, peer);
    const rawReqPath = (typeof body.path === 'string' && body.path.trim())
      ? body.path
      : (searchParams.get('path') ?? '');
    const rawReqFilePath = (typeof body.filePath === 'string' && body.filePath.trim())
      ? body.filePath
      : '';
    const safeReqPath = rawReqPath.trim()
      ? resolveContainedRpcPath(dirPath, rawReqPath, { allowEmptyDot: false })
      : '';
    const safeReqFilePath = rawReqFilePath.trim()
      ? resolveContainedRpcPath(dirPath, rawReqFilePath, { allowEmptyDot: false })
      : '';
    const ep = gateway.has('officeKit/render') ? 'officeKit/render' : 'officeToPdf/render';
    const rawPriority = body.priority;
    const priority = rawPriority === 'background' ? 'background' : 'foreground';
    const renderPayload = {
      ...(safeReqPath ? { path: safeReqPath } : {}),
      ...(safeReqFilePath ? { filePath: safeReqFilePath } : {}),
      ...(typeof body.format === 'string' && body.format.trim() ? { format: body.format.trim() } : {}),
      ...(typeof body.force === 'boolean' ? { force: body.force } : {}),
      ...(typeof body.refresh === 'boolean' ? { refresh: body.refresh } : {}),
      ...(typeof body.page === 'number' && Number.isFinite(body.page) ? { page: body.page } : {}),
      ...(typeof body.dpi === 'number' && Number.isFinite(body.dpi) ? { dpi: body.dpi } : {}),
      ...(typeof body.scale === 'number' && Number.isFinite(body.scale) ? { scale: body.scale } : {}),
      ...((typeof body.sheet === 'string' && body.sheet.trim()) || (typeof body.sheet === 'number' && Number.isFinite(body.sheet))
        ? { sheet: typeof body.sheet === 'string' ? body.sheet.trim() : body.sheet }
        : {}),
      workspaceFileScopeId: sid || params.id,
      workspaceId: params.id,
      priority,
    };
    const result = await gateway.call(ep, renderPayload, { peer });
    const pdfBytes = (Buffer.isBuffer(result) || result instanceof Uint8Array)
      ? result
      : ((Buffer.isBuffer(result?.data) || result?.data instanceof Uint8Array) ? result.data : null);
    if (pdfBytes) {
      sendBinary(res, 200, pdfBytes, 'application/pdf');
      return;
    }
    sendJson(res, 200, { v: 1, preview: result });
  }, { domain: 'files' });

  // ---------------- Pocket IDE: Git Workbench & Shadow Checkpoints ----------------
  async function resolveGitRepoDirOrThrow(paramsId, sessionId, peer) {
    const { dirPath } = await resolveWorkspaceScope(paramsId, sessionId, peer);
    if (!dirPath || !existsSync(dirPath)) {
      throw new GbridgeError(403, 'gbridge/workspace_not_allowed', 'workspace directory unavailable');
    }
    const dir = safeRealpath(dirPath);
    if (!dir || !hasGitMarkerUpward(dir)) {
      throw new GbridgeError(400, 'gbridge/not_a_git_repo', 'current workspace is not inside a Git repository');
    }
    const execOpts = { cwd: dir, encoding: 'utf8', timeout: 8000, maxBuffer: 8 * 1024 * 1024 };
    try {
      const top = (await runGitAsync(['rev-parse', '--show-toplevel'], execOpts)).trim();
      if (!top) throw new Error('not a git repo');
      return { dir, gitRoot: safeRealpath(top) || dir, execOpts };
    } catch {
      throw new GbridgeError(400, 'gbridge/not_a_git_repo', 'current workspace is not inside a Git repository');
    }
  }

  function sanitizeGitRelativePaths(baseDir, rawPaths) {
    if (!Array.isArray(rawPaths) || rawPaths.length === 0) return [];
    const out = [];
    for (const p of rawPaths) {
      const clean = String(p ?? '').trim();
      if (!clean) continue;
      const { realBase, fullPath } = assertContainedWorkspaceLeafPath(baseDir, clean);
      const rel = relative(realBase, fullPath).replace(/\\/g, '/');
      if (!rel || rel === '.') continue;
      if (isProtectedGitPath(rel)) {
        throw new GbridgeError(403, 'gbridge/protected_path', 'direct git operation on .git internals is forbidden');
      }
      out.push(rel);
    }
    return [...new Set(out)];
  }

  router.get('/workspaces/:id/git/status', async (_req, res, { params, searchParams, peer }) => {
    const { dirPath } = await resolveWorkspaceScope(params.id, searchParams.get('sessionId'), peer);
    if (!dirPath || !existsSync(dirPath)) {
      sendJson(res, 200, { v: 1, status: { isRepo: false } });
      return;
    }
    const dir = safeRealpath(dirPath);
    if (!dir || !hasGitMarkerUpward(dir)) {
      sendJson(res, 200, { v: 1, status: { isRepo: false } });
      return;
    }
    const execOpts = { cwd: dir, encoding: 'utf8', timeout: 5000, maxBuffer: 4 * 1024 * 1024 };
    try {
      const inside = (await runGitAsync(['rev-parse', '--is-inside-work-tree'], execOpts)).trim();
      if (inside !== 'true') {
        sendJson(res, 200, { v: 1, status: { isRepo: false } });
        return;
      }
    } catch {
      sendJson(res, 200, { v: 1, status: { isRepo: false } });
      return;
    }
    const [porcelainB, branchesRaw] = await Promise.all([
      runGitAsync(['-c', 'core.quotepath=false', 'status', '--porcelain=v1', '-b', '-uall'], execOpts).catch(() => ''),
      runGitAsync(['for-each-ref', '--format=%(refname:short)', 'refs/heads'], execOpts).catch(() => ''),
    ]);
    const lines = porcelainB.split('\n').filter((l) => l.length > 0);
    let branch = 'HEAD';
    let upstream = null;
    let ahead = 0;
    let behind = 0;
    let stagedCount = 0;
    let unstagedCount = 0;
    let untrackedCount = 0;
    const stagedPaths = [];
    const unstagedPaths = [];
    const untrackedPaths = [];
    for (const line of lines) {
      if (line.startsWith('## ')) {
        const hdr = line.slice(3).trim();
        const bracketMatch = /\[([^\]]+)\]$/.exec(hdr);
        if (bracketMatch) {
          const aMatch = /ahead\s+(\d+)/.exec(bracketMatch[1]);
          const bMatch = /behind\s+(\d+)/.exec(bracketMatch[1]);
          if (aMatch) ahead = Number(aMatch[1]);
          if (bMatch) behind = Number(bMatch[1]);
        }
        const branchPart = hdr.replace(/\s*\[[^\]]+\]$/, '');
        if (branchPart.startsWith('No commits yet on ')) {
          branch = branchPart.slice('No commits yet on '.length).trim();
        } else if (branchPart.includes('...')) {
          const [localB, upB] = branchPart.split('...');
          branch = localB.trim();
          upstream = upB.trim() || null;
        } else {
          branch = branchPart.trim() || 'HEAD';
        }
        continue;
      }
      if (line.length < 4) continue;
      const xy = line.slice(0, 2);
      const x = xy[0];
      const y = xy[1];
      let filePath = line.slice(3).replace(/\r$/, '');
      if (filePath.includes(' -> ')) {
        const parts = filePath.split(' -> ');
        filePath = parts[parts.length - 1];
      }
      filePath = filePath.replace(/^"|"$/g, '');
      if (xy === '??') {
        untrackedCount += 1;
        untrackedPaths.push(filePath);
      } else {
        if (x !== ' ' && x !== '?') {
          stagedCount += 1;
          stagedPaths.push(filePath);
        }
        if (y !== ' ') {
          unstagedCount += 1;
          unstagedPaths.push(filePath);
        }
      }
    }
    const branches = branchesRaw.split('\n').map((s) => s.trim()).filter(Boolean);
    if (branch && branch !== 'HEAD' && !branches.includes(branch)) {
      branches.unshift(branch);
    }
    sendJson(res, 200, {
      v: 1,
      status: {
        isRepo: true,
        branch,
        upstream,
        ahead,
        behind,
        clean: stagedCount === 0 && unstagedCount === 0 && untrackedCount === 0,
        stagedCount,
        unstagedCount,
        untrackedCount,
        stagedPaths,
        unstagedPaths,
        untrackedPaths,
        branches,
      },
    });
  }, { domain: 'files' });

  router.post('/workspaces/:id/git/stage', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req);
    const { dir, execOpts } = await resolveGitRepoDirOrThrow(params.id, body.sessionId || searchParams.get('sessionId'), peer);
    if (body.all === true) {
      await runGitAsync(['add', '-A'], execOpts);
    } else {
      const paths = sanitizeGitRelativePaths(dir, body.paths);
      if (paths.length === 0) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'paths or all:true required');
      }
      await runGitAsync(['add', '--', ...paths], execOpts);
    }
    sendJson(res, 200, { v: 1, staged: true });
  }, { domain: 'files' });

  router.post('/workspaces/:id/git/unstage', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req);
    const { dir, execOpts } = await resolveGitRepoDirOrThrow(params.id, body.sessionId || searchParams.get('sessionId'), peer);
    const hasHead = await runGitAsync(['rev-parse', '--verify', 'HEAD'], execOpts).then(() => true).catch(() => false);
    if (body.all === true) {
      if (hasHead) {
        await runGitAsync(['reset', 'HEAD'], execOpts);
      } else {
        await runGitAsync(['rm', '--cached', '-r', '.'], execOpts).catch(() => {});
      }
    } else {
      const paths = sanitizeGitRelativePaths(dir, body.paths);
      if (paths.length === 0) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'paths or all:true required');
      }
      if (hasHead) {
        await runGitAsync(['reset', 'HEAD', '--', ...paths], execOpts);
      } else {
        await runGitAsync(['rm', '--cached', '-r', '--', ...paths], execOpts);
      }
    }
    sendJson(res, 200, { v: 1, unstaged: true });
  }, { domain: 'files' });

  router.post('/workspaces/:id/git/discard', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req);
    const { dir, execOpts } = await resolveGitRepoDirOrThrow(params.id, body.sessionId || searchParams.get('sessionId'), peer);
    const paths = sanitizeGitRelativePaths(dir, body.paths);
    if (paths.length === 0) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'paths array is required for discard');
    }
    const untrackedRaw = await runGitAsync(['ls-files', '-z', '--others', '--exclude-standard', '--', ...paths], execOpts).catch(() => '');
    const untrackedSet = new Set(untrackedRaw.split('\0').filter(Boolean));
    const tracked = paths.filter((p) => !untrackedSet.has(p));
    if (tracked.length > 0) {
      await runGitAsync(['checkout', 'HEAD', '--', ...tracked], execOpts).catch(async () => {
        await runGitAsync(['checkout', '--', ...tracked], execOpts);
      });
    }
    for (const unt of untrackedSet) {
      const { realBase, fullPath } = assertContainedWorkspaceLeafPath(dir, unt);
      const rel = relative(realBase, fullPath).replace(/\\/g, '/');
      if (fullPath === realBase || !rel || rel === '.') {
        throw new GbridgeError(400, 'gbridge/protected_path', 'cannot discard workspace root directory');
      }
      if (isProtectedGitPath(rel)) {
        throw new GbridgeError(403, 'gbridge/protected_path', 'direct mutation of .git internals is forbidden');
      }
      let targetStat;
      try {
        targetStat = await lstat(fullPath);
      } catch (err) {
        if (err?.code === 'ENOENT') continue;
        throw err;
      }
      if (targetStat.isSymbolicLink()) {
        await unlink(fullPath);
      } else {
        await rm(fullPath, { recursive: true, force: true });
      }
    }
    SAFE_REALPATH_CACHE.clear();
    sendJson(res, 200, { v: 1, discarded: true, count: paths.length });
  }, { domain: 'files' });

  router.post('/workspaces/:id/git/commit', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req);
    const message = String(body.message ?? '').trim();
    if (!message) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'commit message is required');
    }
    const { execOpts } = await resolveGitRepoDirOrThrow(params.id, body.sessionId || searchParams.get('sessionId'), peer);
    if (body.stageAll === true) {
      await runGitAsync(['add', '-A'], execOpts);
    }
    const userName = (await runGitAsync(['config', 'user.name'], execOpts).catch(() => '')).trim();
    const userEmail = (await runGitAsync(['config', 'user.email'], execOpts).catch(() => '')).trim();
    const commitArgs = [];
    if (!userName) commitArgs.push('-c', 'user.name=GrassBag');
    if (!userEmail) commitArgs.push('-c', 'user.email=grassbag@local');
    commitArgs.push('commit', '-m', message);
    try {
      const out = await runGitAsync(commitArgs, { ...execOpts, timeout: 15_000 });
      const sha = (await runGitAsync(['rev-parse', '--short', 'HEAD'], execOpts).catch(() => '')).trim();
      sendJson(res, 200, { v: 1, committed: true, sha, output: out.trim() });
    } catch (err) {
      const stderr = String(err?.stderr || err?.stdout || err?.message || 'git commit failed').trim();
      throw new GbridgeError(400, 'gbridge/git_commit_failed', stderr);
    }
  }, { domain: 'files' });

  router.post('/workspaces/:id/git/push', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req).catch(() => ({}));
    const remoteName = body.remote !== undefined && body.remote !== null && String(body.remote).trim() !== ''
      ? String(body.remote).trim()
      : 'origin';
    if (
      !/^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$/.test(remoteName) ||
      remoteName.includes('..') ||
      remoteName.includes('://') ||
      remoteName.includes(':')
    ) {
      throw new GbridgeError(400, 'gbridge/invalid_git_remote', `invalid Git remote name: ${remoteName}`);
    }
    const { execOpts } = await resolveGitRepoDirOrThrow(params.id, body.sessionId || searchParams.get('sessionId'), peer);
    const pushOpts = { ...execOpts, timeout: 30_000 };
    try {
      const hasUpstream = await runGitAsync(['rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{u}'], execOpts)
        .then(() => true)
        .catch(() => false);
      let out;
      if (hasUpstream && !body.remote) {
        out = await runGitAsync(['push'], pushOpts);
      } else {
        const branch = (await runGitAsync(['rev-parse', '--abbrev-ref', 'HEAD'], execOpts)).trim();
        out = await runGitAsync(['push', '-u', '--', remoteName, branch], pushOpts);
      }
      sendJson(res, 200, { v: 1, pushed: true, output: String(out || '').trim() });
    } catch (err) {
      const stderr = String(err?.stderr || err?.stdout || err?.message || 'git push failed').trim();
      throw new GbridgeError(400, 'gbridge/git_push_failed', stderr);
    }
  }, { domain: 'files' });

  router.post('/workspaces/:id/git/checkout', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req);
    const rawBranch = typeof body.branch === 'string' ? body.branch : String(body.branch ?? '');
    const branch = rawBranch.trim();
    if (!branch) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'branch name is required');
    }
    if (branch.startsWith('-') || /[\x00-\x1f\x7f]/.test(rawBranch)) {
      throw new GbridgeError(400, 'gbridge/invalid_branch_name', `invalid Git branch name: ${branch}`);
    }
    const { execOpts } = await resolveGitRepoDirOrThrow(params.id, body.sessionId || searchParams.get('sessionId'), peer);
    await runGitAsync(['check-ref-format', '--branch', branch], execOpts).catch(() => {
      throw new GbridgeError(400, 'gbridge/invalid_branch_name', `invalid Git branch name: ${branch}`);
    });
    try {
      if (body.create === true) {
        await runGitAsync(['checkout', '-b', branch], execOpts);
      } else {
        await runGitAsync(['checkout', branch], execOpts);
      }
      sendJson(res, 200, { v: 1, branch, switched: true });
    } catch (err) {
      const stderr = String(err?.stderr || err?.stdout || err?.message || 'git checkout failed').trim();
      throw new GbridgeError(400, 'gbridge/git_checkout_failed', stderr);
    }
  }, { domain: 'files' });

  // Shadow Checkpoints: GC-safe Git tree snapshots (including untracked files!) without touching HEAD/index/stash
  async function resolveGitMetaDir(gitRoot, execOpts) {
    const rawGitDir = (await runGitAsync(['rev-parse', '--git-dir'], { ...execOpts, cwd: gitRoot })).trim();
    return isAbsolute(rawGitDir) ? rawGitDir : resolve(gitRoot, rawGitDir);
  }

  async function readCheckpointsManifest(gitMetaDir) {
    const file = join(gitMetaDir, 'grassbag-checkpoints.json');
    try {
      const raw = await readFile(file, 'utf8');
      const parsed = JSON.parse(raw);
      return Array.isArray(parsed?.checkpoints) ? parsed.checkpoints : [];
    } catch {
      return [];
    }
  }

  async function writeCheckpointsManifest(gitMetaDir, checkpoints) {
    const file = join(gitMetaDir, 'grassbag-checkpoints.json');
    const tmp = `${file}.tmp.${randomUUID().slice(0, 8)}`;
    await writeFile(tmp, JSON.stringify({ v: 1, checkpoints: checkpoints.slice(0, 50) }, null, 2), 'utf8');
    await rename(tmp, file);
  }

  async function createShadowCheckpoint(gitRoot, execOpts, label) {
    const gitMetaDir = await resolveGitMetaDir(gitRoot, execOpts);
    const rootOpts = { ...execOpts, cwd: gitRoot };
    const tmpIdx = join(gitMetaDir, `gb-ckpt-idx-${randomUUID().slice(0, 8)}`);
    const realIdx = join(gitMetaDir, 'index');
    if (existsSync(realIdx)) {
      await copyFile(realIdx, tmpIdx).catch(() => {});
    }
    const idxEnv = { ...process.env, GIT_INDEX_FILE: tmpIdx };
    let treeSha = '';
    let commitSha = '';
    try {
      await runGitAsync(['add', '-A'], { ...rootOpts, env: idxEnv });
      treeSha = (await runGitAsync(['write-tree'], { ...rootOpts, env: idxEnv })).trim();
      const headSha = (await runGitAsync(['rev-parse', '--verify', 'HEAD'], rootOpts).catch(() => '')).trim();
      const branch = (await runGitAsync(['rev-parse', '--abbrev-ref', 'HEAD'], rootOpts).catch(() => 'HEAD')).trim();
      const statusLines = (await runGitAsync(['-c', 'core.quotepath=false', 'status', '--porcelain=v1', '-uall'], rootOpts).catch(() => ''))
        .split('\n')
        .filter((l) => l.length >= 4);
      const id = `ckpt-${Date.now().toString(36)}-${randomUUID().slice(0, 6)}`;
      const cleanLabel = String(label || '').trim() || `快照 (${statusLines.length} 个变更文件)`;
      const commitTreeArgs = ['-c', 'user.name=GrassBag', '-c', 'user.email=grassbag@local', 'commit-tree', treeSha];
      if (headSha) commitTreeArgs.push('-p', headSha);
      commitTreeArgs.push('-m', cleanLabel);
      commitSha = (await runGitAsync(commitTreeArgs, rootOpts)).trim();
      if (commitSha) {
        await runGitAsync(['update-ref', `refs/grassbag/checkpoints/${id}`, commitSha], rootOpts).catch(() => {});
      }
      const entry = {
        id,
        label: cleanLabel,
        createdAt: Date.now(),
        treeSha,
        commitSha,
        headSha: headSha || null,
        branch,
        changedCount: statusLines.length,
      };
      const existing = await readCheckpointsManifest(gitMetaDir);
      await writeCheckpointsManifest(gitMetaDir, [entry, ...existing]);
      return entry;
    } finally {
      await unlink(tmpIdx).catch(() => {});
    }
  }

  const MAX_CHECKPOINT_DIFF_FILE_BYTES = 128 * 1024;
  const MAX_CHECKPOINT_DIFF_TOTAL_BYTES = 1024 * 1024;

  function truncateUtf8ByBytes(str, maxBytes) {
    if (!str) return { text: '', truncated: false, bytes: 0 };
    if (maxBytes <= 0) return { text: '', truncated: true, bytes: 0 };
    const totalBytes = Buffer.byteLength(str, 'utf8');
    if (totalBytes <= maxBytes) return { text: str, truncated: false, bytes: totalBytes };
    const buf = Buffer.from(str, 'utf8');
    let end = maxBytes;
    while (end > 0 && (buf[end] & 0xc0) === 0x80) {
      end -= 1;
    }
    const text = buf.subarray(0, end).toString('utf8');
    return { text, truncated: true, bytes: Buffer.byteLength(text, 'utf8') };
  }

  function validateCheckpointRestorePaths(gitRoot, rawPaths) {
    if (!Array.isArray(rawPaths)) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'paths must be an array of relative file paths');
    }
    const out = [];
    const seen = new Set();
    for (const raw of rawPaths) {
      if (typeof raw !== 'string' || !raw.trim()) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'restore path must be a non-empty relative path');
      }
      const trimmed = raw.trim();
      if (trimmed.includes('\0')) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'restore path must not contain NUL bytes');
      }
      if (
        isAbsolute(trimmed) ||
        trimmed.startsWith('/') ||
        trimmed.startsWith('\\') ||
        trimmed.startsWith('~') ||
        /^[A-Za-z]:/.test(trimmed)
      ) {
        throw new GbridgeError(403, 'gbridge/path_outside_workspace', `absolute restore path is forbidden: ${trimmed}`);
      }
      const segments = trimmed.split(/[\\/]+/).filter(Boolean);
      if (segments.length === 0 || segments.some((seg) => seg === '..')) {
        throw new GbridgeError(403, 'gbridge/path_outside_workspace', `restore path traversal is forbidden: ${trimmed}`);
      }
      const normalized = segments.filter((seg) => seg !== '.').join('/');
      if (!normalized || isProtectedGitPath(normalized)) {
        throw new GbridgeError(403, 'gbridge/path_outside_workspace', `invalid restore path: ${trimmed}`);
      }
      const { realBase, fullPath } = assertContainedWorkspaceLeafPath(gitRoot, normalized);
      assertContainedWorkspacePath(gitRoot, normalized);
      const rel = relative(realBase, fullPath).replace(/\\/g, '/');
      if (!rel || rel === '.' || rel === '..' || rel.startsWith('../') || isProtectedGitPath(rel)) {
        throw new GbridgeError(403, 'gbridge/path_outside_workspace', `restore path escapes workspace root: ${trimmed}`);
      }
      if (!seen.has(rel)) {
        seen.add(rel);
        out.push(rel);
      }
    }
    return out;
  }

  async function removeWorkspacePathSafely(gitRoot, relPath) {
    if (isProtectedGitPath(relPath)) {
      throw new GbridgeError(403, 'gbridge/protected_path', `direct mutation of .git internals is forbidden: ${relPath}`);
    }
    const { realBase, fullPath } = assertContainedWorkspaceLeafPath(gitRoot, relPath, { preserveWhitespace: true });
    const rel = relative(realBase, fullPath).replace(/\\/g, '/');
    if (fullPath === realBase || !rel || rel === '.' || rel === '..' || rel.startsWith('../')) {
      throw new GbridgeError(403, 'gbridge/path_outside_workspace', `restore cleanup path escapes workspace root: ${relPath}`);
    }
    if (isProtectedGitPath(rel)) {
      throw new GbridgeError(403, 'gbridge/protected_path', `direct mutation of .git internals is forbidden: ${relPath}`);
    }
    let targetStat;
    try {
      targetStat = await lstat(fullPath);
    } catch (err) {
      if (err?.code === 'ENOENT') return;
      throw err;
    }
    if (targetStat.isSymbolicLink()) {
      await unlink(fullPath);
    } else {
      await rm(fullPath, { recursive: true, force: true });
    }
  }

  async function readBoundedFileHead(fullPath, maxReadBytes) {
    return readRegularWorkspaceFileBounded(fullPath, maxReadBytes, { rejectIfExceeds: false });
  }

  router.get('/workspaces/:id/checkpoints', async (_req, res, { params, searchParams, peer }) => {
    try {
      const { gitRoot, execOpts } = await resolveGitRepoDirOrThrow(params.id, searchParams.get('sessionId'), peer);
      const gitMetaDir = await resolveGitMetaDir(gitRoot, execOpts);
      const checkpoints = await readCheckpointsManifest(gitMetaDir);
      sendJson(res, 200, { v: 1, isRepo: true, checkpoints });
    } catch (err) {
      if (err instanceof GbridgeError && err.code === 'gbridge/not_a_git_repo') {
        sendJson(res, 200, { v: 1, isRepo: false, checkpoints: [] });
        return;
      }
      throw err;
    }
  }, { domain: 'files' });

  router.post('/workspaces/:id/checkpoints', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req).catch(() => ({}));
    const { gitRoot, execOpts } = await resolveGitRepoDirOrThrow(params.id, body.sessionId || searchParams.get('sessionId'), peer);
    const checkpoint = await createShadowCheckpoint(gitRoot, execOpts, body.label);
    sendJson(res, 201, { v: 1, checkpoint });
  }, { domain: 'files' });

  router.get('/workspaces/:id/checkpoints/:checkpointId/diff', async (_req, res, { params, searchParams, peer }) => {
    const targetId = String(params.checkpointId ?? '').trim();
    if (!targetId) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'checkpoint id is required');
    }
    const { gitRoot, execOpts } = await resolveGitRepoDirOrThrow(params.id, searchParams.get('sessionId'), peer);
    const rootOpts = { ...execOpts, cwd: gitRoot, timeout: 10_000 };
    const gitMetaDir = await resolveGitMetaDir(gitRoot, execOpts);
    const list = await readCheckpointsManifest(gitMetaDir);
    const found = list.find((c) => c.id === targetId);
    if (!found || !found.treeSha) {
      throw new GbridgeError(404, 'gbridge/checkpoint_not_found', `checkpoint ${targetId} not found`);
    }

    // Strictly read-only diff against workspace & .git: keep ephemeral index in os.tmpdir().
    const tmpIdx = join(tmpdir(), `gb-ckpt-diff-idx-${randomUUID().slice(0, 12)}`);
    const idxEnv = { ...process.env, GIT_INDEX_FILE: tmpIdx };
    const idxOpts = { ...rootOpts, env: idxEnv };

    try {
      await runGitAsync(['read-tree', found.treeSha], idxOpts);
      const [nameStatusRaw, numstatRaw, othersRaw] = await Promise.all([
        runGitAsync(['-c', 'core.quotepath=false', 'diff', '--name-status', '--no-renames'], idxOpts),
        runGitAsync(['-c', 'core.quotepath=false', 'diff', '--numstat', '--no-renames'], idxOpts),
        runGitAsync(['-c', 'core.quotepath=false', 'ls-files', '--others', '--exclude-standard'], idxOpts).catch(() => ''),
      ]);

      const numstatByPath = new Map();
      for (const line of numstatRaw.split('\n')) {
        if (!line) continue;
        const parts = line.split('\t');
        if (parts.length < 3) continue;
        const relPath = parts.slice(2).join('\t').replace(/\r$/, '');
        if (!relPath) continue;
        const isBinary = parts[0] === '-' && parts[1] === '-';
        numstatByPath.set(relPath, {
          additions: isBinary ? 0 : (Number.parseInt(parts[0], 10) || 0),
          deletions: isBinary ? 0 : (Number.parseInt(parts[1], 10) || 0),
          binary: isBinary,
        });
      }

      const trackedEntries = [];
      const seenPaths = new Set();
      for (const line of nameStatusRaw.split('\n')) {
        if (!line) continue;
        const tabIdx = line.indexOf('\t');
        if (tabIdx <= 0) continue;
        const code = line.slice(0, tabIdx).trim();
        const relPath = line.slice(tabIdx + 1).replace(/\r$/, '');
        if (!relPath || seenPaths.has(relPath)) continue;
        seenPaths.add(relPath);
        let status = 'modified';
        if (code.startsWith('D')) status = 'deleted';
        else if (code.startsWith('A')) status = 'added';
        else if (code.startsWith('R')) status = 'renamed';
        trackedEntries.push({ path: relPath, status, addedSinceCheckpoint: false });
      }

      const addedEntries = [];
      for (const rawLine of othersRaw.split('\n')) {
        const relPath = rawLine.replace(/\r$/, '').trim();
        if (!relPath || seenPaths.has(relPath)) continue;
        seenPaths.add(relPath);
        addedEntries.push({ path: relPath, status: 'added', addedSinceCheckpoint: true });
      }

      let diffByFile = null;
      if (trackedEntries.length > 0) {
        try {
          const combinedRaw = await runGitAsync(
            ['-c', 'core.quotepath=false', 'diff', '--no-renames'],
            { ...idxOpts, maxBuffer: 8 * 1024 * 1024 },
          );
          diffByFile = splitUnifiedGitDiffByFile(combinedRaw);
        } catch {
          diffByFile = null;
        }
      }

      const allEntries = [...trackedEntries, ...addedEntries].sort((a, b) => a.path.localeCompare(b.path));
      const files = [];
      let remainingTotalBytes = MAX_CHECKPOINT_DIFF_TOTAL_BYTES;
      let anyTruncated = false;
      let totalAdditions = 0;
      let totalDeletions = 0;

      for (const entry of allEntries) {
        let additions = 0;
        let deletions = 0;
        let binary = false;
        let rawDiff = '';
        let fileOversized = false;

        if (!entry.addedSinceCheckpoint) {
          const statInfo = numstatByPath.get(entry.path);
          if (statInfo) {
            additions = statInfo.additions;
            deletions = statInfo.deletions;
            binary = statInfo.binary;
          }
          if (diffByFile !== null) {
            rawDiff = diffByFile.get(entry.path) ?? '';
          } else if (remainingTotalBytes > 0) {
            try {
              rawDiff = await runGitAsync(
                ['-c', 'core.quotepath=false', 'diff', '--no-renames', '--', entry.path],
                { ...idxOpts, maxBuffer: MAX_CHECKPOINT_DIFF_FILE_BYTES * 2 },
              );
            } catch {
              fileOversized = true;
              rawDiff = `diff --git a/${entry.path} b/${entry.path}\n--- a/${entry.path}\n+++ b/${entry.path}\n... (diff truncated: exceeds per-file limit)`;
            }
          } else {
            fileOversized = true;
          }
          if (/Binary files .* differ/.test(rawDiff)) {
            binary = true;
          }
        } else {
          try {
            const { fullPath } = assertContainedWorkspaceLeafPath(gitRoot, entry.path);
            const lst = lstatSync(fullPath);
            if (lst.isSymbolicLink()) {
              additions = 1;
              rawDiff = `diff --git a/${entry.path} b/${entry.path}\nnew file mode 120000\n--- /dev/null\n+++ b/${entry.path}\n@@ -0,0 +1 @@\n+<symlink>`;
            } else if (lst.isFile()) {
              const probeLimit = MAX_CHECKPOINT_DIFF_FILE_BYTES + 1;
              const headBuf = lst.size > 0
                ? await readBoundedFileHead(fullPath, Math.min(lst.size, probeLimit))
                : Buffer.alloc(0);
              if (headBuf.includes(0)) {
                binary = true;
                rawDiff = `diff --git a/${entry.path} b/${entry.path}\nBinary files /dev/null and b/${entry.path} differ`;
              } else {
                fileOversized = lst.size > MAX_CHECKPOINT_DIFF_FILE_BYTES;
                const text = headBuf.toString('utf8');
                const lines = text.length === 0 ? [] : text.split('\n');
                if (lines.length > 0 && lines[lines.length - 1] === '') lines.pop();
                additions = lines.length;
                const header = `diff --git a/${entry.path} b/${entry.path}\nnew file mode 100644\n--- /dev/null\n+++ b/${entry.path}`;
                rawDiff = lines.length > 0
                  ? `${header}\n@@ -0,0 +1,${lines.length} @@\n${lines.map((l) => `+${l}`).join('\n')}`
                  : header;
              }
            }
          } catch {
            // File disappeared or unreadable during diff; keep metadata entry cleanly.
          }
        }

        const fileBudget = Math.min(MAX_CHECKPOINT_DIFF_FILE_BYTES, remainingTotalBytes);
        const bounded = truncateUtf8ByBytes(rawDiff.trimEnd(), fileBudget);
        const fileTruncated = fileOversized || bounded.truncated;
        if (fileTruncated) anyTruncated = true;
        remainingTotalBytes = Math.max(0, remainingTotalBytes - bounded.bytes);
        totalAdditions += additions;
        totalDeletions += deletions;

        files.push({
          path: entry.path,
          status: entry.status,
          additions,
          deletions,
          binary,
          truncated: fileTruncated,
          diff: bounded.text,
        });
      }

      const joinedRaw = files.map((f) => f.diff).filter(Boolean).join('\n');
      const finalCombined = truncateUtf8ByBytes(joinedRaw, MAX_CHECKPOINT_DIFF_TOTAL_BYTES);
      if (finalCombined.truncated) anyTruncated = true;

      sendJson(res, 200, {
        v: 1,
        checkpoint: found,
        checkpointId: found.id,
        files,
        diff: finalCombined.text,
        totalAdditions,
        totalDeletions,
        truncated: anyTruncated,
      });
    } finally {
      await unlink(tmpIdx).catch(() => {});
    }
  }, { domain: 'files' });

  router.post('/workspaces/:id/checkpoints/restore', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req);
    const targetId = String(body.id ?? body.checkpointId ?? '').trim();
    if (!targetId) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'checkpoint id is required');
    }
    const { gitRoot, execOpts } = await resolveGitRepoDirOrThrow(params.id, body.sessionId || searchParams.get('sessionId'), peer);
    const rootOpts = { ...execOpts, cwd: gitRoot };
    const gitMetaDir = await resolveGitMetaDir(gitRoot, execOpts);
    const list = await readCheckpointsManifest(gitMetaDir);
    const found = list.find((c) => c.id === targetId);
    if (!found || !found.treeSha) {
      throw new GbridgeError(404, 'gbridge/checkpoint_not_found', `checkpoint ${targetId} not found`);
    }

    const hasPathsField = body.paths !== undefined && body.paths !== null;
    if (hasPathsField && !Array.isArray(body.paths)) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'paths must be an array of relative file paths');
    }
    const selectedPaths = hasPathsField && body.paths.length > 0
      ? validateCheckpointRestorePaths(gitRoot, body.paths)
      : [];
    const isPartial = selectedPaths.length > 0;

    let backup = null;
    if (body.skipAutoBackup !== true) {
      const dirty = (await runGitAsync(['status', '--porcelain=v1', '-uall'], rootOpts).catch(() => '')).trim();
      if (dirty || isPartial) {
        const suffix = isPartial ? ` (${selectedPaths.length} 个文件)` : '';
        backup = await createShadowCheckpoint(gitRoot, execOpts, `回滚前自动备份 -> ${found.label}${suffix}`);
      }
    }

    const prevTreeFilesRaw = await runGitAsync(['ls-tree', '-r', '-z', '--name-only', found.treeSha], rootOpts);
    const targetFileSet = new Set(prevTreeFilesRaw.split('\0').filter((s) => s.length > 0));
    const currentTrackedAndUntrackedRaw = await runGitAsync(
      ['ls-files', '-z', '--cached', '--others', '--exclude-standard'],
      rootOpts,
    ).catch(() => '');
    const currentFiles = currentTrackedAndUntrackedRaw.split('\0').filter((s) => s.length > 0);

    if (isPartial) {
      const matchesSelected = (relFile) =>
        selectedPaths.some((sel) => relFile === sel || relFile.startsWith(`${sel}/`));
      const pathsToCheckout = [];
      for (const tf of targetFileSet) {
        if (matchesSelected(tf)) {
          pathsToCheckout.push(tf);
        }
      }
      // Remove files added after checkpoint that were explicitly selected for rollback.
      for (const relFile of currentFiles) {
        if (!targetFileSet.has(relFile) && matchesSelected(relFile)) {
          await removeWorkspacePathSafely(gitRoot, relFile);
        }
      }
      for (const sel of selectedPaths) {
        if (!targetFileSet.has(sel) && !pathsToCheckout.some((p) => p.startsWith(`${sel}/`))) {
          await removeWorkspacePathSafely(gitRoot, sel);
        }
      }
      if (pathsToCheckout.length > 0) {
        const tmpIdx = join(gitMetaDir, `gb-restore-idx-${randomUUID().slice(0, 8)}`);
        const idxEnv = { ...process.env, GIT_INDEX_FILE: tmpIdx };
        try {
          await runGitAsync(['read-tree', found.treeSha], { ...rootOpts, env: idxEnv });
          await runGitAsync(['checkout-index', '-f', '--', ...pathsToCheckout], { ...rootOpts, env: idxEnv });
        } finally {
          await unlink(tmpIdx).catch(() => {});
        }
      }
      SAFE_REALPATH_CACHE.clear();
      sendJson(res, 200, {
        v: 1,
        restored: true,
        partial: true,
        restoredPaths: selectedPaths,
        checkpoint: found,
        autoBackup: backup,
        backupCheckpointId: backup?.id ?? null,
      });
      return;
    }

    // Full restore: materialize exact treeSha into working directory and remove files created after that snapshot.
    for (const relFile of currentFiles) {
      if (!targetFileSet.has(relFile)) {
        await removeWorkspacePathSafely(gitRoot, relFile);
      }
    }
    const tmpIdx = join(gitMetaDir, `gb-restore-idx-${randomUUID().slice(0, 8)}`);
    const idxEnv = { ...process.env, GIT_INDEX_FILE: tmpIdx };
    try {
      await runGitAsync(['read-tree', found.treeSha], { ...rootOpts, env: idxEnv });
      await runGitAsync(['checkout-index', '-a', '-f'], { ...rootOpts, env: idxEnv });
    } finally {
      await unlink(tmpIdx).catch(() => {});
    }
    SAFE_REALPATH_CACHE.clear();
    sendJson(res, 200, {
      v: 1,
      restored: true,
      partial: false,
      restoredPaths: [...targetFileSet],
      checkpoint: found,
      autoBackup: backup,
      backupCheckpointId: backup?.id ?? null,
    });
  }, { domain: 'files' });

  router.delete('/workspaces/:id/checkpoints/:checkpointId', async (_req, res, { params, searchParams, peer }) => {
    const { gitRoot, execOpts } = await resolveGitRepoDirOrThrow(params.id, searchParams.get('sessionId'), peer);
    const gitMetaDir = await resolveGitMetaDir(gitRoot, execOpts);
    const list = await readCheckpointsManifest(gitMetaDir);
    const next = list.filter((c) => c.id !== params.checkpointId);
    await writeCheckpointsManifest(gitMetaDir, next);
    await runGitAsync(['update-ref', '-d', `refs/grassbag/checkpoints/${params.checkpointId}`], { ...execOpts, cwd: gitRoot }).catch(() => {});
    sendJson(res, 200, { v: 1, deleted: next.length !== list.length });
  }, { domain: 'files' });

  // ---------------- Pocket IDE: Live :PORT Sniffer & HTTP Reverse Proxy Preview ----------------
  function hintForDevPort(port) {
    if (port === 5173 || port === 5174 || port === 4173) return 'Vite';
    if (port === 3000 || port === 3001) return 'Web / Next.js';
    if (port === 4321) return 'Astro';
    if (port === 8000 || port === 8080 || port === 8888) return 'HTTP / Python / Go';
    if (port === 5000 || port === 5001) return 'Flask / Dev';
    if (port === 4200) return 'Angular';
    if (port === 8501) return 'Streamlit';
    if (port === 7860) return 'Gradio';
    return 'Local Server';
  }

  async function discoverListeningLoopbackPorts(excludedPorts = new Set()) {
    const found = new Map(); // port -> { port, address, label }
    const skipPort = (p) => (
      !Number.isInteger(p) ||
      p < 1024 ||
      p > 65535 ||
      p === 5037 || // ADB server
      (p >= 3081 && p <= 3099 && excludedPorts.has(p)) ||
      excludedPorts.has(p)
    );
    const parseProcNetTcp = (raw, isV6 = false) => {
      const lines = raw.split('\n').slice(1);
      for (const line of lines) {
        const cols = line.trim().split(/\s+/);
        if (cols.length < 4) continue;
        // st === '0A' is TCP_LISTEN
        if (cols[3].toUpperCase() !== '0A') continue;
        const localParts = cols[1].split(':');
        if (localParts.length !== 2) continue;
        const port = parseInt(localParts[1], 16);
        if (skipPort(port)) continue;
        if (!found.has(port)) {
          found.set(port, {
            port,
            address: isV6 ? '::1' : '127.0.0.1',
            frameworkHint: hintForDevPort(port),
          });
        }
      }
    };
    let readProc = false;
    for (const [procFile, isV6] of [['/proc/net/tcp', false], ['/proc/net/tcp6', true]]) {
      if (existsSync(procFile)) {
        try {
          parseProcNetTcp(await readFile(procFile, 'utf8'), isV6);
          readProc = true;
        } catch (_procErr) {
          // Non-fatal: /proc/net/tcp may be restricted in hardened sandboxes.
        }
      }
    }
    if (!readProc && process.platform === 'darwin' && process.env.GBRIDGE_LOCAL_IOS !== '1') {
      let stdout = '';
      for (const lsofBin of ['lsof', '/usr/sbin/lsof']) {
        try {
          const res = await execFileAsync(lsofBin, ['-nP', '-iTCP', '-sTCP:LISTEN', '-F', 'pn'], {
            encoding: 'utf8',
            timeout: 1800,
            maxBuffer: 2 * 1024 * 1024,
          });
          stdout = String(res.stdout || '');
          break;
        } catch (_lsofErr) {
          // Try next candidate path (/usr/sbin/lsof when Electron GUI PATH omits /usr/sbin).
        }
      }
      for (const line of stdout.split('\n')) {
        if (!line.startsWith('n')) continue;
        const m = /:(\d+)$/.exec(line.trim());
        if (!m) continue;
        const port = Number(m[1]);
        if (skipPort(port)) continue;
        if (!found.has(port)) {
          found.set(port, {
            port,
            address: '127.0.0.1',
            frameworkHint: hintForDevPort(port),
          });
        }
      }
    } else if (!readProc && process.platform === 'win32') {
      try {
        const { stdout } = await execFileAsync('netstat', ['-ano', '-p', 'TCP'], {
          encoding: 'utf8',
          timeout: 2200,
          maxBuffer: 2 * 1024 * 1024,
        });
        for (const line of String(stdout || '').split(/\r?\n/)) {
          const trimmed = line.trim();
          if (!trimmed.toUpperCase().startsWith('TCP')) continue;
          const cols = trimmed.split(/\s+/);
          if (cols.length < 4 || cols[3].toUpperCase() !== 'LISTENING') continue;
          const localAddr = cols[1];
          const m = /:(\d+)$/.exec(localAddr);
          if (!m) continue;
          const port = Number(m[1]);
          if (skipPort(port)) continue;
          if (!found.has(port)) {
            found.set(port, {
              port,
              address: '127.0.0.1',
              frameworkHint: hintForDevPort(port),
            });
          }
        }
      } catch (_winNetstatErr) {
        // Non-fatal: netstat may be unavailable in constrained environments.
      }
    }
    // Prioritize well-known frontend dev ports first, then ascending port number
    const preferred = new Set([5173, 3000, 8080, 8000, 4321, 5174, 4173, 5000, 7860, 8501]);
    return [...found.values()].sort((a, b) => {
      const ap = preferred.has(a.port) ? 0 : 1;
      const bp = preferred.has(b.port) ? 0 : 1;
      return ap - bp || a.port - b.port;
    });
  }

  const MAX_PREVIEW_RESPONSE_BYTES = 24 * 1024 * 1024;

  const parseValidControlPort = (raw) => {
    if (raw === undefined || raw === null) return 0;
    const str = String(raw).trim();
    if (!/^\d+$/.test(str)) return 0;
    const n = Number(str);
    return Number.isInteger(n) && n >= 1 && n <= 65535 ? n : 0;
  };

  const getInternalControlPorts = () => {
    const ports = new Set();
    for (const envKey of ['IOS_NATIVE_RPC_PORT', 'GRASSBAG_IOS_SUPERVISOR_PORT']) {
      const p = parseValidControlPort(process.env[envKey]);
      if (p > 0) ports.add(p);
    }
    return ports;
  };

  router.get('/ports', async (_req, res, { lanPort }) => {
    const excluded = new Set([5037, ...getInternalControlPorts()]);
    if (Number.isInteger(Number(lanPort)) && Number(lanPort) > 0) {
      excluded.add(Number(lanPort));
    }
    const webPort = Number(resolveLocalWebServerInfo(ctx).port ?? 0);
    if (Number.isInteger(webPort) && webPort > 0) {
      excluded.add(webPort);
    }
    const ports = await discoverListeningLoopbackPorts(excluded);
    sendJson(res, 200, { v: 1, ports });
  }, { domain: 'files' });

  const PREVIEW_SANDBOX_CSP = 'sandbox allow-scripts allow-forms allow-popups allow-modals allow-downloads';

  const handlePortPreviewProxy = async (req, res, { params, searchParams, lanPort }) => {
    const port = Number(params.port);
    if (!Number.isInteger(port) || port < 1024 || port > 65535 || port === 5037) {
      throw new GbridgeError(400, 'gbridge/invalid_preview_port', 'preview port must be an unprivileged user port (1024-65535)');
    }
    const ownWebPort = Number(resolveLocalWebServerInfo(ctx).port ?? 0);
    const internalControlPorts = getInternalControlPorts();
    if (
      (Number.isInteger(Number(lanPort)) && port === Number(lanPort)) ||
      (ownWebPort > 0 && port === ownWebPort) ||
      internalControlPorts.has(port)
    ) {
      throw new GbridgeError(403, 'gbridge/preview_self_forbidden', 'cannot proxy preview requests back into the DSH/gbridge or internal control port');
    }
    const rawUrlStr = String(req.url || '');
    const hashIdx = rawUrlStr.indexOf('#');
    const rawNoHash = hashIdx >= 0 ? rawUrlStr.slice(0, hashIdx) : rawUrlStr;
    const qIdx = rawNoHash.indexOf('?');
    const rawPathname = qIdx >= 0 ? rawNoHash.slice(0, qIdx) : rawNoHash;
    const rawQueryPart = qIdx >= 0 ? rawNoHash.slice(qIdx + 1) : '';
    let normalizedRawPathname = rawPathname;
    try {
      normalizedRawPathname = new URL(rawUrlStr, 'http://gbridge.local').pathname;
    } catch {
      // Keep rawPathname as-is if URL parsing fails.
    }
    const hadTrailingSlash = normalizedRawPathname.length > 1 && normalizedRawPathname.endsWith('/');
    const previewPrefixMatch = /^(?:\/gbridge\/v1)?\/preview\/[^/]+(\/.*)?$/.exec(normalizedRawPathname);
    let restPath;
    if (previewPrefixMatch) {
      restPath = previewPrefixMatch[1] || '/';
    } else if (params.rest) {
      const reencoded = String(params.rest)
        .split('/')
        .map((seg) => encodeURIComponent(seg))
        .join('/');
      restPath = `/${reencoded}${hadTrailingSlash && !reencoded.endsWith('/') ? '/' : ''}`;
    } else {
      restPath = '/';
    }
    const qs = rawQueryPart
      ? rawQueryPart
          .split('&')
          .filter((part) => part && part !== '__gb_token' && !part.startsWith('__gb_token='))
          .join('&')
      : (() => {
          const fwdParams = new URLSearchParams(searchParams);
          fwdParams.delete('__gb_token');
          return fwdParams.toString();
        })();
    const targetPath = `${restPath}${qs ? `?${qs}` : ''}`;
    if (
      (typeof params.rest === 'string' && /[\x00-\x1f\x7f]/.test(params.rest)) ||
      /[\x00-\x1f\x7f]/.test(targetPath)
    ) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'preview target path must not contain control characters');
    }

    const sanitizePreviewHeaderValue = (raw) => {
      if (typeof raw !== 'string') return '';
      if (/[\r\n]/.test(raw)) return '';
      const cleaned = raw.replace(/[\x00-\x1f\x7f]+/g, '').trim();
      if (!cleaned || /[^\x20-\x7e\x80-\xff]/.test(cleaned)) return '';
      return cleaned;
    };

    const rawTotalTimeout = Number(process.env.GBRIDGE_PREVIEW_TOTAL_TIMEOUT_MS);
    const previewTotalTimeoutMs = Number.isFinite(rawTotalTimeout) && rawTotalTimeout > 0
      ? Math.floor(rawTotalTimeout)
      : 20_000;

    const method = (req.method || 'GET').toUpperCase();
    const hasBody = method !== 'GET' && method !== 'HEAD';
    const bodyBuf = hasBody ? await readRawBody(req, 16 * 1024 * 1024) : null;

    const fwdHeaders = {
      host: `localhost:${port}`,
      'accept-encoding': 'identity', // uncompressed so Flutter loopback proxy can inject inspector script cleanly
    };
    for (const hdr of ['accept', 'accept-language', 'content-type', 'user-agent', 'cache-control']) {
      const safeVal = sanitizePreviewHeaderValue(req.headers?.[hdr]);
      if (safeVal) {
        fwdHeaders[hdr] = safeVal;
      }
    }
    if (bodyBuf && bodyBuf.length > 0) {
      fwdHeaders['content-length'] = String(bodyBuf.length);
    }

    const proxyToHost = (hostname, totalTimeoutMs = previewTotalTimeoutMs) => new Promise((resolveProxy, rejectProxy) => {
      let settled = false;
      let activeUpstreamRes = null;
      let totalTimer = null;
      const cleanup = () => {
        if (totalTimer !== null) {
          clearTimeout(totalTimer);
          totalTimer = null;
        }
        res.removeListener('close', onClientClose);
      };
      const succeedProxy = () => {
        if (settled) return;
        settled = true;
        cleanup();
        resolveProxy();
      };
      const safeDestroyUpstream = () => {
        const sock = activeUpstreamRes?.socket || upstreamReq.socket;
        if (sock && typeof sock.on === 'function') {
          sock.on('error', ignoreCleanupError);
        }
        if (activeUpstreamRes && activeUpstreamRes.listenerCount('error') === 0) {
          activeUpstreamRes.on('error', ignoreCleanupError);
        }
        if (upstreamReq.listenerCount('error') === 0) {
          upstreamReq.on('error', ignoreCleanupError);
        }
        try { activeUpstreamRes?.destroy(); } catch (destroyErr) { ignoreCleanupError(destroyErr); }
        try { upstreamReq.destroy(); } catch (destroyErr) { ignoreCleanupError(destroyErr); }
      };
      const failProxy = (err) => {
        if (settled) return;
        settled = true;
        cleanup();
        safeDestroyUpstream();
        rejectProxy(err);
      };

      const upstreamReq = httpRequest(
        {
          hostname,
          port,
          method,
          path: targetPath,
          headers: fwdHeaders,
          agent: false,
          timeout: 12_000,
        },
        (upstreamRes) => {
          activeUpstreamRes = upstreamRes;
          upstreamRes.on('error', (err) => {
            if (settled) return;
            if (!upstreamRes.complete) {
              failProxy(
                new GbridgeError(
                  502,
                  'gbridge/preview_upstream_aborted',
                  `local server ${hostname}:${port} aborted response stream: ${err?.code || err?.message || 'aborted'}`,
                ),
              );
              return;
            }
            failProxy(err);
          });
          if (settled) {
            safeDestroyUpstream();
            return;
          }
          const chunks = [];
          let total = 0;
          const declaredLen = Number(upstreamRes.headers['content-length']);
          if (Number.isFinite(declaredLen) && declaredLen > MAX_PREVIEW_RESPONSE_BYTES) {
            failProxy(new GbridgeError(413, 'gbridge/preview_response_too_large', 'upstream preview response exceeds 24MB'));
            return;
          }
          upstreamRes.on('data', (c) => {
            if (settled) return;
            if (total + c.length > MAX_PREVIEW_RESPONSE_BYTES) {
              failProxy(new GbridgeError(413, 'gbridge/preview_response_too_large', 'upstream preview response exceeds 24MB'));
              return;
            }
            total += c.length;
            chunks.push(c);
          });
          upstreamRes.on('close', () => {
            if (!settled && !upstreamRes.complete) {
              failProxy(
                new GbridgeError(
                  502,
                  'gbridge/preview_upstream_aborted',
                  `local server ${hostname}:${port} closed response stream prematurely`,
                ),
              );
            }
          });
          upstreamRes.on('end', () => {
            if (settled) return;
            if (!upstreamRes.complete) {
              failProxy(
                new GbridgeError(
                  502,
                  'gbridge/preview_upstream_aborted',
                  `local server ${hostname}:${port} ended response stream before completion`,
                ),
              );
              return;
            }
            const payload = Buffer.concat(chunks, total);
            const safeContentType = sanitizePreviewHeaderValue(upstreamRes.headers['content-type']) || 'application/octet-stream';
            const outHeaders = securityHeaders({
              'content-type': safeContentType,
              'content-length': payload.length,
              'content-security-policy': PREVIEW_SANDBOX_CSP,
              'referrer-policy': 'no-referrer',
            });
            const safeLocation = sanitizePreviewHeaderValue(upstreamRes.headers.location);
            if (safeLocation) {
              outHeaders['x-gbridge-upstream-location'] = safeLocation;
            }
            if (!res.headersSent && !res.writableEnded) {
              res.writeHead(upstreamRes.statusCode || 200, outHeaders);
              res.end(payload);
            }
            succeedProxy();
          });
        },
      );
      totalTimer = setTimeout(() => {
        failProxy(
          new GbridgeError(
            504,
            'gbridge/preview_timeout',
            `local server ${hostname}:${port} exceeded total preview timeout (${totalTimeoutMs}ms)`,
          ),
        );
      }, totalTimeoutMs);
      totalTimer.unref?.();
      const onClientClose = () => {
        if (!res.writableEnded) {
          safeDestroyUpstream();
          succeedProxy();
        }
      };
      res.once('close', onClientClose);
      upstreamReq.once('close', cleanup);
      upstreamReq.on('timeout', () => {
        failProxy(new GbridgeError(504, 'gbridge/preview_timeout', `local server ${hostname}:${port} timed out`));
      });
      upstreamReq.on('error', (err) => {
        failProxy(err);
      });
      if (bodyBuf && bodyBuf.length > 0) {
        upstreamReq.write(bodyBuf);
      }
      upstreamReq.end();
    });

    try {
      await proxyToHost('127.0.0.1');
    } catch (firstErr) {
      if (firstErr?.code === 'ECONNREFUSED') {
        try {
          await proxyToHost('::1');
          return;
        } catch (_v6Err) {
          if (_v6Err instanceof GbridgeError) throw _v6Err;
          // Report original 502 unreachable error below.
        }
      }
      if (firstErr instanceof GbridgeError) throw firstErr;
      throw new GbridgeError(
        502,
        'gbridge/preview_unreachable',
        `cannot connect to localhost:${port}: ${firstErr?.code || firstErr?.message || 'error'}`,
      );
    }
  };

  router.get('/preview/:port/:rest*', handlePortPreviewProxy, { domain: 'files' });
  router.post('/preview/:port/:rest*', handlePortPreviewProxy, { domain: 'files' });
  router.put('/preview/:port/:rest*', handlePortPreviewProxy, { domain: 'files' });
  router.patch('/preview/:port/:rest*', handlePortPreviewProxy, { domain: 'files' });
  router.delete('/preview/:port/:rest*', handlePortPreviewProxy, { domain: 'files' });

  // Helper to list currently live/in-memory agent session IDs without resuming cold historical sessions.
  const listLiveAgentIdsIfAvailable = () => {
    const agents = ctx?.get?.('agents');
    if (!agents || typeof agents !== 'object') return null;
    try {
      if (agents instanceof Map) {
        return [...agents.keys()].map(String).filter(Boolean);
      }
      if (typeof agents.listActiveIds === 'function') {
        const ids = agents.listActiveIds();
        if (Array.isArray(ids)) return ids.map(String).filter(Boolean);
      }
      if (typeof agents.list === 'function') {
        const list = agents.list();
        if (Array.isArray(list)) {
          return list
            .map((a) => String(a?.id ?? a?.sessionId ?? a?.agentId ?? ''))
            .filter(Boolean);
        }
      }
      for (const mapKey of ['active', 'agents', 'sessions', 'instances', 'live']) {
        const m = agents[mapKey];
        if (m instanceof Map) {
          return [...m.keys()].map(String).filter(Boolean);
        }
      }
    } catch {
      return null;
    }
    return null;
  };

  // ---------------- Terminal ----------------
  router.get('/terminals', async (_req, res, { searchParams, peer }) => {
    const explicitSid = searchParams.get('sessionId') || searchParams.get('agentId');
    if (explicitSid) {
      const list = await gateway.call('terminal/list', { sessionId: explicitSid }, { peer }).catch(() => []);
      const terminals = (Array.isArray(list) ? list : []).map((t) => {
        if (t?.id) trackBounded(terminalSessionMap, String(t.id), explicitSid);
        return { ...t, sessionId: explicitSid };
      });
      sendJson(res, 200, { v: 1, terminals });
      return;
    }
    const liveIds = listLiveAgentIdsIfAvailable();
    const visibleLiveIds = liveIds !== null && ephemeralSessions
      ? ephemeralSessions.filterSessionIdList(liveIds)
      : liveIds;
    const targetSids = visibleLiveIds !== null
      ? visibleLiveIds.slice(0, 6)
      : await listRecentSessionIds(gateway, peer, 6, ephemeralSessions);
    if (targetSids.length === 0) {
      sendJson(res, 200, { v: 1, terminals: [] });
      return;
    }
    const settled = await Promise.allSettled(
      targetSids.map(async (sid) => {
        const list = await gateway.call('terminal/list', { sessionId: sid }, { peer });
        return (Array.isArray(list) ? list : []).map((t) => {
          if (t?.id) trackBounded(terminalSessionMap, String(t.id), sid);
          return { ...t, sessionId: sid };
        });
      }),
    );
    const merged = [];
    const seen = new Set();
    for (const r of settled) {
      if (r.status !== 'fulfilled') continue;
      for (const item of r.value) {
        const key = String(item?.id ?? '');
        if (!key || seen.has(key)) continue;
        seen.add(key);
        merged.push(item);
      }
    }
    sendJson(res, 200, { v: 1, terminals: merged });
  }, { domain: 'terminal' });

  router.get('/terminals/shells', async (_req, res, { searchParams, peer }) => {
    let agentId = searchParams.get('agentId') || searchParams.get('sessionId') || undefined;
    if (!agentId) {
      const recent = await listRecentSessionIds(gateway, peer, 1, ephemeralSessions);
      agentId = recent[0];
    }
    if (agentId) {
      try {
        const shells = await gateway.call('terminal/shells', { agentId }, { peer });
        sendJson(res, 200, { v: 1, shells });
        return;
      } catch (err) {
        logSuppressed(ctx?.logger, 'workspace', err, { level: 'debug', detail: 'terminal/shells RPC failed, falling back to local shell probe' });
      }
    }
    const candidates = process.platform === 'win32'
      ? [
          process.env.SHELL,
          'pwsh.exe',
          'powershell.exe',
          process.env.COMSPEC,
          'C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe',
          'C:\\Windows\\System32\\cmd.exe',
        ].filter(Boolean)
      : [process.env.SHELL, '/bin/zsh', '/bin/bash', '/bin/sh'].filter(Boolean);
    const unique = [...new Set(candidates)].filter((p) =>
      process.platform === 'win32' ? (!isFilesystemPath(p) || existsSync(p)) : existsSync(p),
    );
    const fallbackShells = unique.map((p, idx) => ({
      path: p,
      name: basename(p),
      isDefault: idx === 0,
    }));
    sendJson(res, 200, { v: 1, shells: fallbackShells });
  }, { domain: 'terminal' });

  router.post('/terminals', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    let agentId = body.agentId ?? body.sessionId;
    if (!agentId && typeof body.cwd === 'string' && body.cwd.trim() && gateway.has('session/list')) {
      const targetReal = safeRealpath(body.cwd.trim());
      if (targetReal) {
        const raw = await gateway.call('session/list', {}, { peer }).catch(() => null);
        const list = Array.isArray(raw)
          ? raw
          : (Array.isArray(raw?.items) ? raw.items : (Array.isArray(raw?.sessions) ? raw.sessions : []));
        const visible = ephemeralSessions ? ephemeralSessions.filterRawSessions(list) : list;
        const matchedSession = visible.find((s) => {
          const sCwd = s?.cwd ?? s?.projections?.values?.workingDirectory ?? s?.projections?.workingDirectory;
          return typeof sCwd === 'string' && safeRealpath(sCwd) === targetReal;
        });
        if (matchedSession) {
          agentId = matchedSession.sessionId ?? matchedSession.id;
        }
      }
    }
    if (!agentId) {
      const recent = await listRecentSessionIds(gateway, peer, 1, ephemeralSessions);
      agentId = recent[0];
    }
    if (!agentId) {
      throw new GbridgeError(400, 'gbridge/validation_error', 'sessionId is required to create a terminal when no session exists');
    }
    const wdState = ephemeralSessions?.ensureWorkDir?.(String(agentId));
    if (wdState?.expired) {
      throw new GbridgeError(
        410,
        'gbridge/ephemeral_expired',
        '临时终端所属会话已过期，请重新打开终端',
      );
    }
    let termReq;
    if (body?.request !== undefined) {
      if (!body.request || typeof body.request !== 'object' || Array.isArray(body.request)) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'terminal request must be an object');
      }
      const reqSrc = body.request;
      termReq = {
        ...reqSrc,
        id: (typeof reqSrc.id === 'string' && reqSrc.id.trim()) ? reqSrc.id.trim() : (body.id || randomUUID()),
        cols: parseIntClamped(reqSrc.cols ?? body.cols ?? 80, 80, 10, 500),
        rows: parseIntClamped(reqSrc.rows ?? body.rows ?? 24, 24, 4, 200),
      };
    } else {
      termReq = {
        id: body.id || randomUUID(),
        cols: parseIntClamped(body.cols ?? 80, 80, 10, 500),
        rows: parseIntClamped(body.rows ?? 24, 24, 4, 200),
        ...(body.shellPath || body.shell ? { shellPath: body.shellPath ?? body.shell } : {}),
      };
    }
    const terminal = await gateway.call('terminal/create', {
      agentId,
      request: termReq,
    }, { peer });
    const termId = String(terminal?.id ?? termReq.id);
    trackBounded(terminalSessionMap, termId, String(agentId));
    sendJson(res, 201, {
      v: 1,
      terminal: {
        ...(terminal && typeof terminal === 'object' ? terminal : { id: termId }),
        sessionId: String(agentId),
      },
    });
  }, { domain: 'terminal' });

  const resolveTerminalOwningAgentId = async (termId, explicitAgentId, peer) => {
    if (explicitAgentId) return String(explicitAgentId);
    const cached = terminalSessionMap.get(termId);
    if (cached) return cached;
    const recent = await listRecentSessionIds(gateway, peer, 8, ephemeralSessions);
    if (gateway.has('terminal/list') && recent.length > 0) {
      for (const sid of recent) {
        const listed = await gateway.call('terminal/list', { sessionId: sid }, { peer })
          .catch(() => gateway.call('terminal/list', { agentId: sid }, { peer }).catch(() => null));
        const arr = Array.isArray(listed) ? listed : (Array.isArray(listed?.terminals) ? listed.terminals : []);
        if (arr.some((t) => String(t?.id ?? t?.terminalId ?? '') === String(termId))) {
          trackBounded(terminalSessionMap, String(termId), String(sid));
          return String(sid);
        }
      }
    }
    return recent[0];
  };

  router.patch('/terminals/:id', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const agentId = await resolveTerminalOwningAgentId(
      params.id,
      body.agentId ?? body.sessionId,
      peer,
    );
    const results = {};
    if (typeof body.title === 'string') {
      results.rename = await gateway.call('terminal/rename', {
        ...(agentId ? { agentId } : {}),
        id: params.id,
        title: body.title,
      }, { peer });
    }
    if (
      typeof body.cols === 'number' &&
      typeof body.rows === 'number' &&
      Number.isFinite(body.cols) &&
      Number.isFinite(body.rows)
    ) {
      const cols = Math.max(10, Math.min(500, Math.round(body.cols)));
      const rows = Math.max(4, Math.min(200, Math.round(body.rows)));
      if (typeof hub?.sendTerminalResize === 'function' && hub.sendTerminalResize(params.id, cols, rows)) {
        results.resize = { ok: true, via: 'uplink', cols, rows };
      } else if (gateway.has('terminal/resize')) {
        results.resize = await gateway.call('terminal/resize', {
          ...(agentId ? { agentId } : {}),
          id: params.id,
          terminalId: params.id,
          cols,
          rows,
        }, { peer });
      }
    }
    // Note: in DSH 0.2.2-rc.5 `terminal/retain` is a stream endpoint (`mode: 'stream'`) managed via
    // WS terminal channel subscriptions; never invoke it as unary RPC.
    sendJson(res, 200, { v: 1, results });
  }, { domain: 'terminal' });

  router.delete('/terminals/:id', async (_req, res, { params, searchParams, peer }) => {
    const agentId = await resolveTerminalOwningAgentId(
      params.id,
      searchParams.get('agentId') || searchParams.get('sessionId'),
      peer,
    );
    const result = await gateway.call('terminal/close', {
      ...(agentId ? { agentId } : {}),
      id: params.id,
    }, { peer });
    terminalSessionMap.delete(params.id);
    sendJson(res, 200, { v: 1, closed: true, result });
  }, { domain: 'terminal' });

  // ---------------- Subagents, Teams, Trajectory & Jobs ----------------
  router.get('/sessions/:id/projections', async (_req, res, { params, peer }) => {
    const projections = await gateway.call('session/projections', { sessionId: params.id }, { peer });
    sendJson(res, 200, { v: 1, sessionId: params.id, projections });
  }, { domain: 'subagents' });

  router.post('/subagents/:id/prompt', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req, Math.max(DEFAULT_MAX_UPLOAD_BYTES, 16 * 1024 * 1024));
    const src = body.request && typeof body.request === 'object' ? body.request : body;
    const allowedImageMimes = new Set(['image/png', 'image/jpeg', 'image/webp', 'image/gif']);
    const rawParts = Array.isArray(src.content)
      ? src.content
      : [{ type: 'text', text: String(src.text ?? body.text ?? '') }];
    const content = [];
    for (const p of rawParts) {
      if (!p || typeof p !== 'object') continue;
      if (p.type === 'text' && typeof p.text === 'string') {
        content.push({ type: 'text', text: p.text });
      } else if (p.type === 'image') {
        let mt = String(p.mediaType || p.mimeType || '').toLowerCase();
        if (mt === 'image/jpg') mt = 'image/jpeg';
        if (allowedImageMimes.has(mt) && typeof p.data === 'string' && p.data) {
          content.push({
            type: 'image',
            mediaType: mt,
            data: p.data,
            ...(typeof p.name === 'string' && p.name ? { name: p.name } : {}),
          });
        }
      }
    }
    // DSH 0.2.2-rc.5 `subagents/prompt` strictCodec allows ONLY:
    // `{ requestId, childSessionId, delivery, content, clientTimeZone? }` (NO `mode` or `parentSessionId`).
    const requestObj = {
      requestId: String(src.requestId || body.requestId || randomUUID()),
      childSessionId: params.id,
      delivery: src.delivery === 'queue' ? 'queue' : 'steer',
      content: content.length > 0 ? content : [{ type: 'text', text: '' }],
      ...(typeof (src.clientTimeZone ?? body.clientTimeZone) === 'string' && (src.clientTimeZone ?? body.clientTimeZone)
        ? { clientTimeZone: String(src.clientTimeZone ?? body.clientTimeZone) }
        : {}),
    };
    const result = await gateway.call('subagents/prompt', { request: requestObj }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'subagents' });

  router.post('/subagents/:id/interrupt', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    let result;
    if (gateway.has('subagents/interruptByUser')) {
      result = await gateway.call('subagents/interruptByUser', {
        childSessionId: params.id,
      }, { peer });
    } else if (body.parentSessionId && gateway.has('subagents/interruptByParent')) {
      result = await gateway.call('subagents/interruptByParent', {
        childSessionId: params.id,
        parentSessionId: String(body.parentSessionId),
        mode: body.mode || 'continuable',
      }, { peer }).catch(async () => {
        if (gateway.has('session/cancel')) {
          return gateway.call('session/cancel', { request: { sessionId: params.id } }, { peer })
            .catch(() => gateway.call('session/cancel', { sessionId: params.id }, { peer }));
        }
        throw new GbridgeError(501, 'gbridge/endpoint_unsupported', 'subagent interrupt failed');
      });
    } else if (gateway.has('session/cancel')) {
      result = await gateway.call('session/cancel', { request: { sessionId: params.id } }, { peer })
        .catch(() => gateway.call('session/cancel', { sessionId: params.id }, { peer }));
    } else {
      throw new GbridgeError(501, 'gbridge/endpoint_unsupported', 'host DSH does not expose subagent interrupt');
    }
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'subagents' });

  router.get('/jobs', async (_req, res, { searchParams, peer }) => {
    const explicitSid = searchParams.get('sessionId') || undefined;
    if (!gateway.has('job/list')) {
      sendJson(res, 200, { v: 1, jobs: [] });
      return;
    }
    if (!explicitSid) {
      // Fast-path: check direct `ctx.jobs` service or live in-memory agents so cold-start Stage 2
      // NEVER wakes up to 8 dormant historical sessions just to discover 0 running jobs!
      const jobsSvc = ctx?.get?.('jobs');
      if (jobsSvc && typeof jobsSvc.list === 'function') {
        try {
          const direct = await Promise.resolve(jobsSvc.list());
          if (Array.isArray(direct)) {
            sendJson(res, 200, { v: 1, jobs: direct });
            return;
          }
        } catch {
          // Fall through to agent/RPC path.
        }
      }
    }
    const liveIds = !explicitSid ? listLiveAgentIdsIfAvailable() : null;
    const sids = explicitSid
      ? [explicitSid]
      : ((liveIds !== null && ephemeralSessions ? ephemeralSessions.filterSessionIdList(liveIds) : liveIds) !== null
          ? (ephemeralSessions ? ephemeralSessions.filterSessionIdList(liveIds) : liveIds).slice(0, 8)
          : await listRecentSessionIds(gateway, peer, 8, ephemeralSessions));
    if (sids.length === 0) {
      sendJson(res, 200, { v: 1, jobs: [] });
      return;
    }
    const settled = await Promise.allSettled(
      sids.map(async (sid) => {
        const frame = await readFirstStreamFrame(gateway, 'job/list', { request: { sessionId: sid } }, peer, 1200);
        const list = Array.isArray(frame?.jobs)
          ? frame.jobs
          : (Array.isArray(frame?.items) ? frame.items : (Array.isArray(frame) ? frame : []));
        return list.map((j) => {
          const jid = String(j?.id ?? j?.jobId ?? '');
          if (jid) trackBounded(jobSessionMap, jid, sid);
          return { ...(j && typeof j === 'object' ? j : {}), sessionId: j?.sessionId ?? sid };
        });
      }),
    );
    const jobs = [];
    const seen = new Set();
    for (const r of settled) {
      if (r.status !== 'fulfilled') continue;
      for (const j of r.value) {
        const key = String(j?.id ?? j?.jobId ?? '');
        if (key && seen.has(key)) continue;
        if (key) seen.add(key);
        jobs.push(j);
      }
    }
    sendJson(res, 200, { v: 1, jobs });
  }, { domain: 'jobs' });

  router.post('/jobs/:id/kill', async (req, res, { params, searchParams, peer }) => {
    const body = await readJsonBody(req).catch(() => ({}));
    let sessionId = body?.sessionId || searchParams.get('sessionId') || jobSessionMap.get(params.id);
    if (!sessionId) {
      const recent = await listRecentSessionIds(gateway, peer, 1, ephemeralSessions);
      sessionId = recent[0];
    }
    const result = await gateway.call('job/kill', {
      request: {
        ...(sessionId ? { sessionId } : {}),
        jobId: params.id,
      },
    }, { peer });
    phoneState?.notifyJobState?.(params.id, 'killed', 'job_killed');
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'jobs' });

  // ---------------- Schedule (Automation) ----------------
  router.get('/schedules', async (_req, res, { peer }) => {
    const ep = gateway.has('schedule/catalog') ? 'schedule/catalog' : 'schedule/list';
    const raw = await gateway.call(ep, {}, { peer });
    const schedules = Array.isArray(raw)
      ? raw
      : (Array.isArray(raw?.items) ? raw.items : (Array.isArray(raw?.schedules) ? raw.schedules : []));
    sendJson(res, 200, { v: 1, schedules });
  }, { domain: 'schedule' });

  router.post('/schedules', async (req, res, { peer }) => {
    const body = await readJsonBody(req);
    let requestObj;
    if (body?.request !== undefined) {
      if (!body.request || typeof body.request !== 'object' || Array.isArray(body.request)) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'schedule request must be an object');
      }
      const reqSrc = body.request;
      const title = String(reqSrc.title ?? reqSrc.name ?? '').trim();
      const prompt = String(reqSrc.prompt ?? reqSrc.command ?? '').trim();
      const timing = resolveScheduleTiming(reqSrc);
      if (!title) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule title is required');
      if (!prompt) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule prompt is required');
      if (!timing) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule timing or cronExpr is required');
      if (
        reqSrc.target !== undefined &&
        (
          !reqSrc.target ||
          typeof reqSrc.target !== 'object' ||
          Array.isArray(reqSrc.target) ||
          typeof reqSrc.target.kind !== 'string' ||
          !reqSrc.target.kind.trim()
        )
      ) {
        throw new GbridgeError(400, 'gbridge/validation_error', 'schedule target must specify a valid kind');
      }
      requestObj = {
        ...reqSrc,
        title: title.slice(0, 120),
        prompt,
        timing,
        target: reqSrc.target ?? resolveScheduleTarget(reqSrc),
      };
    } else {
      const title = String(body.title ?? body.name ?? '').trim();
      const prompt = String(body.prompt ?? body.command ?? '').trim();
      const timing = resolveScheduleTiming(body);
      if (!title) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule title is required');
      if (!prompt) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule prompt is required');
      if (!timing) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule timing or cronExpr is required');
      requestObj = {
        title: title.slice(0, 120),
        prompt,
        timing,
        target: resolveScheduleTarget(body),
      };
    }
    const created = await gateway.call('schedule/create', { request: requestObj }, { peer });
    sendJson(res, 201, { v: 1, schedule: created });
  }, { domain: 'schedule' });

  router.get('/schedules/:id/history', async (_req, res, { params, searchParams, peer }) => {
    const limit = parseIntClamped(searchParams.get('limit') ?? 20, 20, 1, 100);
    const before = searchParams.get('before') || undefined;
    const history = await gateway.call('schedule/history', {
      request: {
        id: params.id,
        limit,
        ...(before ? { before } : {}),
      },
    }, { peer });
    sendJson(res, 200, { v: 1, history });
  }, { domain: 'schedule' });

  router.patch('/schedules/:id', async (req, res, { params, peer }) => {
    const body = await readJsonBody(req);
    const ep = gateway.has('schedule/edit') ? 'schedule/edit' : 'schedule/update';
    if (ep === 'schedule/edit') {
      let requestObj;
      if (body?.request !== undefined) {
        if (!body.request || typeof body.request !== 'object' || Array.isArray(body.request)) {
          throw new GbridgeError(400, 'gbridge/validation_error', 'schedule request must be an object');
        }
        const reqSrc = body.request;
        if (reqSrc.action !== 'update' && reqSrc.action !== 'delete') {
          throw new GbridgeError(400, 'gbridge/validation_error', 'schedule edit action must be update or delete');
        }
        if (
          reqSrc.expectedUpdatedAt !== undefined &&
          reqSrc.expectedUpdatedAt !== null &&
          typeof reqSrc.expectedUpdatedAt !== 'string' &&
          typeof reqSrc.expectedUpdatedAt !== 'number'
        ) {
          throw new GbridgeError(400, 'gbridge/validation_error', 'schedule expectedUpdatedAt must be a string or number');
        }
        if (reqSrc.action === 'delete') {
          requestObj = {
            id: params.id,
            action: 'delete',
            ...(reqSrc.expectedUpdatedAt ? { expectedUpdatedAt: reqSrc.expectedUpdatedAt } : {}),
          };
        } else {
          if (!reqSrc.patch || typeof reqSrc.patch !== 'object' || Array.isArray(reqSrc.patch)) {
            throw new GbridgeError(400, 'gbridge/validation_error', 'schedule update patch must be an object');
          }
          const patchSrc = reqSrc.patch;
          const patch = { ...patchSrc };
          if (patchSrc.title !== undefined || patchSrc.name !== undefined) {
            const rawTitle = patchSrc.title !== undefined ? patchSrc.title : patchSrc.name;
            const title = typeof rawTitle === 'string' ? rawTitle.trim() : '';
            if (!title) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule title must be a non-empty string');
            patch.title = title.slice(0, 120);
          }
          if (patchSrc.prompt !== undefined || patchSrc.command !== undefined) {
            const rawPrompt = patchSrc.prompt !== undefined ? patchSrc.prompt : patchSrc.command;
            const prompt = typeof rawPrompt === 'string' ? rawPrompt.trim() : '';
            if (!prompt) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule prompt must be a non-empty string');
            patch.prompt = prompt;
          }
          if (patchSrc.timing !== undefined) {
            const timing = resolveScheduleTiming({ timing: patchSrc.timing });
            if (!timing) throw new GbridgeError(400, 'gbridge/validation_error', 'schedule timing must specify a valid kind');
            patch.timing = timing;
          } else {
            const timing = resolveScheduleTiming(patchSrc);
            if (timing) patch.timing = timing;
          }
          if (
            patchSrc.target !== undefined &&
            (
              !patchSrc.target ||
              typeof patchSrc.target !== 'object' ||
              Array.isArray(patchSrc.target) ||
              typeof patchSrc.target.kind !== 'string' ||
              !patchSrc.target.kind.trim()
            )
          ) {
            throw new GbridgeError(400, 'gbridge/validation_error', 'schedule target must specify a valid kind');
          }
          if (patchSrc.active !== undefined && typeof patchSrc.active !== 'boolean') {
            throw new GbridgeError(400, 'gbridge/validation_error', 'schedule active must be a boolean');
          }
          if (patchSrc.enabled !== undefined && patchSrc.active === undefined) {
            if (typeof patchSrc.enabled !== 'boolean') {
              throw new GbridgeError(400, 'gbridge/validation_error', 'schedule enabled must be a boolean');
            }
            patch.active = patchSrc.enabled;
          }
          if (Object.keys(patch).length === 0) {
            throw new GbridgeError(400, 'gbridge/validation_error', 'schedule update patch must not be empty');
          }
          requestObj = {
            id: params.id,
            action: 'update',
            patch,
            ...(reqSrc.expectedUpdatedAt ? { expectedUpdatedAt: reqSrc.expectedUpdatedAt } : {}),
          };
        }
      } else if (body?.action === 'delete') {
        requestObj = {
          id: params.id,
          action: 'delete',
          ...(body.expectedUpdatedAt ? { expectedUpdatedAt: body.expectedUpdatedAt } : {}),
        };
      } else {
        const patch = body?.patch && typeof body.patch === 'object' ? { ...body.patch } : {};
        if (typeof body.title === 'string' && body.title.trim()) patch.title = body.title.trim();
        else if (typeof body.name === 'string' && body.name.trim()) patch.title = body.name.trim();
        if (typeof body.prompt === 'string' && body.prompt.trim()) patch.prompt = body.prompt.trim();
        const timing = resolveScheduleTiming(body);
        if (timing) patch.timing = timing;
        if (body.target && typeof body.target === 'object') patch.target = body.target;
        if (typeof body.active === 'boolean') patch.active = body.active;
        else if (typeof body.enabled === 'boolean') patch.active = body.enabled;
        requestObj = {
          id: params.id,
          action: 'update',
          patch,
          ...(body.expectedUpdatedAt ? { expectedUpdatedAt: body.expectedUpdatedAt } : {}),
        };
      }
      const result = await gateway.call('schedule/edit', { request: requestObj }, { peer });
      sendJson(res, 200, { v: 1, result });
      return;
    }
    const result = await gateway.call(ep, { ...body, scheduleId: params.id, id: params.id }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'schedule' });

  router.delete('/schedules/:id', async (_req, res, { params, peer }) => {
    if (gateway.has('schedule/delete')) {
      const result = await gateway.call('schedule/delete', { scheduleId: params.id, id: params.id }, { peer });
      sendJson(res, 200, { v: 1, deleted: true, result });
      return;
    }
    const result = await gateway.call('schedule/edit', {
      request: { id: params.id, action: 'delete' },
    }, { peer });
    sendJson(res, 200, { v: 1, deleted: true, result });
  }, { domain: 'schedule' });

  router.post('/schedules/prune', async (_req, res, { peer }) => {
    const result = await gateway.call('schedule/deleteInactive', {}, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'schedule' });

  router.post('/schedules/:id/run', async (_req, res, { params, peer }) => {
    const result = await gateway.call('schedule/run', { request: { id: params.id } }, { peer });
    sendJson(res, 200, { v: 1, result });
  }, { domain: 'schedule' });
}
