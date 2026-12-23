/**
 * Zero-dependency server-side archive inspector & single-entry extractor for GrassBag preview.
 * Supports:
 *   - ZIP (`.zip`, `.jar`, `.apk`, `.aab`, `.ipa`, `.whl`, `.epub`, `.vsix`, `.nupkg`, `.docx`, `.xlsx`, `.pptx`, `.odt`, `.ods`, `.odp`, `.gbag` when PK)
 *   - TAR (`.tar`)
 *   - TAR.GZ / TGZ (`.tar.gz`, `.tgz`, `.gbag` when gzip)
 *   - Standalone GZIP (`.gz`)
 *
 * Security:
 *   - Rejects zip-slip traversal (`..`, absolute paths, NUL bytes)
 *   - Enforces strict entry count cap and streaming zip-bomb byte cap during inflate
 */

import { lstat, open, stat } from 'node:fs/promises';
import { basename } from 'node:path';
import { Readable } from 'node:stream';
import { createGunzip, createInflateRaw, gunzipSync, inflateRawSync } from 'node:zlib';
import { ignoreCleanupError } from './diagnostics.js';
import { OPEN_NOFOLLOW, OPEN_READ_NONBLOCK_FLAGS } from './safe-fs.js';

const DEFAULT_MAX_ENTRIES = 2500;
const DEFAULT_MAX_EXTRACT_BYTES = 8 * 1024 * 1024;
const MAX_ZIP_EOCD_SCAN = 65535 + 22;
const MAX_ZIP_CENTRAL_RECORDS = 50_000;
const MAX_TAR_SCAN_BYTES = 128 * 1024 * 1024;
const MAX_TAR_META_BYTES = 64 * 1024;
const MAX_SAFE_TAR_INT = Number.MAX_SAFE_INTEGER - 511;
const MAX_SAFE_TAR_INT_BIGINT = BigInt(MAX_SAFE_TAR_INT);

function normalizeArchiveEntryPath(rawPath) {
  if (typeof rawPath !== 'string') return '';
  const cleaned = rawPath
    .replace(/\0.*$/, '')
    .replace(/\\/g, '/')
    .replace(/^\.\/+/, '')
    .replace(/^\/+/, '');
  const parts = cleaned.split('/').filter((p) => p.length > 0 && p !== '.');
  if (parts.some((p) => p === '..')) return '';
  return parts.join('/');
}

function dosDateTimeToMs(dosTime, dosDate) {
  if (!dosDate) return null;
  const year = ((dosDate >> 9) & 0x7f) + 1980;
  const month = ((dosDate >> 5) & 0x0f) - 1;
  const day = dosDate & 0x1f;
  const hour = (dosTime >> 11) & 0x1f;
  const minute = (dosTime >> 5) & 0x3f;
  const second = (dosTime & 0x1f) * 2;
  if (month < 0 || month > 11 || day < 1 || day > 31) return null;
  return Date.UTC(year, month, day, hour, minute, second);
}

function parseOctal(buf, start, len) {
  const slice = buf.subarray(start, start + len);
  if (slice.length > 0 && (slice[0] & 0x80) !== 0) {
    // GNU base-256 big-endian extension: only accept non-negative values (0x80 prefix)
    if (slice[0] !== 0x80) {
      throw Object.assign(
        new Error('Invalid negative or out-of-range GNU base-256 value in TAR header'),
        { status: 422 },
      );
    }
    let val = 0n;
    for (let i = 1; i < slice.length; i++) {
      val = (val << 8n) | BigInt(slice[i]);
      if (val > MAX_SAFE_TAR_INT_BIGINT) {
        throw Object.assign(
          new Error('TAR GNU base-256 header value exceeds safe integer limit'),
          { status: 413 },
        );
      }
    }
    return Number(val);
  }
  const str = slice.toString('ascii').replace(/\0.*$/, '').trim();
  if (!str) return 0;
  const parsed = parseInt(str, 8);
  return Number.isSafeInteger(parsed) && parsed >= 0 && parsed <= MAX_SAFE_TAR_INT ? parsed : 0;
}

function readStringNullTerm(buf, start, len) {
  const slice = buf.subarray(start, start + len);
  const nul = slice.indexOf(0);
  return (nul >= 0 ? slice.subarray(0, nul) : slice).toString('utf8');
}

function isZeroBlock(buf) {
  for (let i = 0; i < buf.length; i++) {
    if (buf[i] !== 0) return false;
  }
  return true;
}

function parsePaxRecords(buf) {
  const out = {};
  if (!Buffer.isBuffer(buf) || buf.length === 0) return out;
  let offset = 0;
  while (offset < buf.length) {
    const spaceIdx = buf.indexOf(0x20, offset);
    if (spaceIdx <= offset) break;
    const lenStr = buf.subarray(offset, spaceIdx).toString('ascii');
    if (!/^\d+$/.test(lenStr)) break;
    const byteLen = Number(lenStr);
    const recordEnd = offset + byteLen;
    if (!Number.isSafeInteger(byteLen) || byteLen <= (spaceIdx - offset + 1) || recordEnd > buf.length) {
      break;
    }
    let contentEnd = recordEnd;
    if (contentEnd > spaceIdx + 1 && buf[contentEnd - 1] === 0x0a) {
      contentEnd -= 1;
    }
    const eqIdx = buf.indexOf(0x3d, spaceIdx + 1);
    if (eqIdx > spaceIdx + 1 && eqIdx < contentEnd) {
      const key = buf.subarray(spaceIdx + 1, eqIdx).toString('utf8');
      const val = buf.subarray(eqIdx + 1, contentEnd).toString('utf8');
      out[key] = val;
    }
    offset = recordEnd;
  }
  return out;
}

function resolveEffectiveTarSize(rawSize, pendingPax) {
  if (pendingPax && typeof pendingPax.size === 'string') {
    const trimmed = pendingPax.size.trim();
    if (/^\d+$/.test(trimmed)) {
      const parsed = Number(trimmed);
      if (Number.isSafeInteger(parsed) && parsed >= 0 && parsed <= Number.MAX_SAFE_INTEGER - 511) {
        return parsed;
      }
    }
  }
  return rawSize;
}

function mapArchiveOpenError(err) {
  const c = err?.code;
  if (c === 'ELOOP' || c === 'EMLINK' || c === 'EFTYPE') {
    return Object.assign(new Error('Refusing to follow symbolic link'), { code: c, status: 403 });
  }
  if (c === 'ENOENT' || c === 'ENOTDIR') {
    return Object.assign(new Error('Archive file does not exist'), { code: c, status: 404 });
  }
  if (c === 'EACCES' || c === 'EPERM') {
    return Object.assign(new Error('Permission denied reading archive'), { code: c, status: 403 });
  }
  if (c === 'EISDIR') {
    return Object.assign(new Error('Archive path is not a regular file'), { code: c, status: 400 });
  }
  return err;
}

async function openRegularArchiveFile(filePath) {
  if (!OPEN_NOFOLLOW) {
    let lst;
    try {
      lst = await lstat(filePath);
    } catch (err) {
      throw mapArchiveOpenError(err);
    }
    if (lst.isSymbolicLink()) {
      throw Object.assign(new Error('Refusing to follow symbolic link'), { code: 'ELOOP', status: 403 });
    }
  }
  let fh;
  try {
    fh = await open(filePath, OPEN_READ_NONBLOCK_FLAGS);
  } catch (err) {
    throw mapArchiveOpenError(err);
  }
  try {
    const st = await fh.stat();
    if (!st.isFile()) {
      throw Object.assign(new Error('Archive path is not a regular file'), {
        code: st.isDirectory() ? 'EISDIR' : 'ENOTREG',
        status: 400,
      });
    }
    return { fh, size: st.size };
  } catch (err) {
    await fh.close().catch(ignoreCleanupError);
    throw err;
  }
}

async function readExactAt(fh, length, position) {
  if (length <= 0) return Buffer.alloc(0);
  const buf = Buffer.allocUnsafe(length);
  let off = 0;
  while (off < length) {
    const { bytesRead } = await fh.read(buf, off, length - off, position + off);
    if (bytesRead <= 0) break;
    off += bytesRead;
  }
  return off === length ? buf : buf.subarray(0, off);
}

function createFhReadStream(fh, chunkSize = 65_536) {
  let pos = 0;
  let inFlight = null;
  const stream = new Readable({
    read() {
      if (inFlight || this.destroyed) return;
      const buf = Buffer.allocUnsafe(chunkSize);
      const p = fh.read(buf, 0, chunkSize, pos).then(
        ({ bytesRead }) => {
          inFlight = null;
          if (this.destroyed) return;
          if (bytesRead <= 0) this.push(null);
          else {
            pos += bytesRead;
            this.push(bytesRead === chunkSize ? buf : buf.subarray(0, bytesRead));
          }
        },
        (err) => {
          inFlight = null;
          if (!this.destroyed) this.destroy(err);
        },
      );
      inFlight = p;
    },
    destroy(err, cb) {
      if (inFlight) inFlight.then(() => cb(err), () => cb(err));
      else cb(err);
    },
  });
  stream.waitIdle = () => (inFlight ? inFlight.then(() => {}, () => {}) : Promise.resolve());
  return stream;
}

async function detectArchiveKind(fh, size, filePath) {
  const lower = filePath.toLowerCase();
  const header = await readExactAt(fh, Math.min(512, size), 0);

  if (
    header.length >= 4 &&
    header[0] === 0x50 &&
    header[1] === 0x4b &&
    (header[2] === 0x03 || header[2] === 0x05 || header[2] === 0x07) &&
    (header[3] === 0x04 || header[3] === 0x06 || header[3] === 0x08)
  ) {
    return { kind: 'zip', header };
  }
  if (header.length >= 2 && header[0] === 0x1f && header[1] === 0x8b) {
    const isTarGz = lower.endsWith('.tar.gz') ||
      lower.endsWith('.tgz') ||
      lower.endsWith('.gbag') ||
      lower.endsWith('.taz');
    if (isTarGz) return { kind: 'tar.gz', header };
    // Probe first 512 decompressed bytes to detect unnamed tar-inside-gzip archives too!
    const probe = await readGzipPrefix(fh, 512).catch(() => null);
    if (probe && probe.length >= 263 && probe.subarray(257, 262).toString('ascii') === 'ustar') {
      return { kind: 'tar.gz', header };
    }
    return { kind: 'gzip', header };
  }
  if (header.length >= 263 && header.subarray(257, 262).toString('ascii') === 'ustar') {
    return { kind: 'tar', header };
  }
  if (lower.endsWith('.tar')) {
    return { kind: 'tar', header };
  }
  return { kind: 'unsupported', header };
}

function readGzipPrefix(fh, maxBytes) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let settled = false;
    const src = createFhReadStream(fh);
    const gz = createGunzip();
    const finish = (err, buf) => {
      if (settled) return;
      settled = true;
      src.destroy();
      gz.destroy();
      src.waitIdle().then(() => (err ? reject(err) : resolve(buf)));
    };
    src.on('error', (err) => finish(err));
    gz.on('error', (err) => finish(err));
    gz.on('data', (chunk) => {
      const need = maxBytes - total;
      if (need > 0) {
        chunks.push(chunk.length > need ? chunk.subarray(0, need) : chunk);
        total += Math.min(chunk.length, need);
      }
      if (total >= maxBytes) {
        finish(null, Buffer.concat(chunks, total));
      }
    });
    gz.on('end', () => finish(null, Buffer.concat(chunks, total)));
    src.pipe(gz);
  });
}

async function parseZipCentralDirectory(fh, fileSize) {
  const scanLen = Math.min(fileSize, MAX_ZIP_EOCD_SCAN);
  const tailOffset = fileSize - scanLen;
  const tail = await readExactAt(fh, scanLen, tailOffset);

  let eocdPos = -1;
  for (let i = tail.length - 22; i >= 0; i--) {
    if (
      tail[i] === 0x50 &&
      tail[i + 1] === 0x4b &&
      tail[i + 2] === 0x05 &&
      tail[i + 3] === 0x06
    ) {
      eocdPos = i;
      break;
    }
  }
  if (eocdPos < 0) {
    throw new Error('Invalid ZIP archive: End of Central Directory record not found');
  }

  const totalEntries = tail.readUInt16LE(eocdPos + 10);
  const cdSize = tail.readUInt32LE(eocdPos + 12);
  const cdOffset = tail.readUInt32LE(eocdPos + 16);
  if (cdOffset + cdSize > fileSize || cdSize > 32 * 1024 * 1024) {
    throw new Error('ZIP central directory offset/size out of bounds');
  }

  const cdBuf = await readExactAt(fh, cdSize, cdOffset);

  const records = [];
  let scannedRecords = 0;
  let truncated = false;
  let pos = 0;
  while (pos + 46 <= cdBuf.length) {
    if (
      cdBuf[pos] !== 0x50 ||
      cdBuf[pos + 1] !== 0x4b ||
      cdBuf[pos + 2] !== 0x01 ||
      cdBuf[pos + 3] !== 0x02
    ) {
      break;
    }
    if (scannedRecords >= MAX_ZIP_CENTRAL_RECORDS) {
      truncated = true;
      break;
    }
    scannedRecords += 1;
    const flags = cdBuf.readUInt16LE(pos + 8);
    const method = cdBuf.readUInt16LE(pos + 10);
    const modTime = cdBuf.readUInt16LE(pos + 12);
    const modDate = cdBuf.readUInt16LE(pos + 14);
    const compressedSize = cdBuf.readUInt32LE(pos + 20);
    const uncompressedSize = cdBuf.readUInt32LE(pos + 24);
    const nameLen = cdBuf.readUInt16LE(pos + 28);
    const extraLen = cdBuf.readUInt16LE(pos + 30);
    const commentLen = cdBuf.readUInt16LE(pos + 32);
    const localHeaderOffset = cdBuf.readUInt32LE(pos + 42);
    const nameStart = pos + 46;
    const nameEnd = nameStart + nameLen;
    if (nameEnd > cdBuf.length) break;

    const rawName = cdBuf.subarray(nameStart, nameEnd).toString('utf8');
    const isDir = rawName.endsWith('/');
    const normPath = normalizeArchiveEntryPath(rawName);
    if (normPath) {
      const parts = normPath.split('/');
      records.push({
        path: normPath,
        name: parts[parts.length - 1],
        isDir,
        size: isDir ? 0 : uncompressedSize,
        compressedSize: isDir ? 0 : compressedSize,
        modifiedAt: dosDateTimeToMs(modTime, modDate),
        method,
        encrypted: Boolean(flags & 0x01),
        localHeaderOffset,
      });
    }
    pos = nameEnd + extraLen + commentLen;
  }
  return { totalEntries, records, truncated };
}

async function listTarArchive(fh, isGzip, maxEntries) {
  return new Promise((resolve, reject) => {
    const entries = [];
    let totalEntries = 0;
    let totalSize = 0;
    let truncated = false;
    let settled = false;

    let buf = Buffer.alloc(0);
    let state = 'header'; // 'header' | 'skip' | 'capture-longname' | 'capture-pax'
    let bytesRemaining = 0;
    let padRemaining = 0;
    let captureChunks = [];
    let pendingLongName = null;
    let pendingPax = null;
    let scannedBytes = 0;

    const src = createFhReadStream(fh);
    const stream = isGzip ? src.pipe(createGunzip()) : src;

    const finish = (err) => {
      if (settled) return;
      settled = true;
      src.destroy();
      if (isGzip) stream.destroy();
      src.waitIdle().then(() => {
        if (err) {
          reject(err);
        } else {
          resolve({
            format: isGzip ? 'tar.gz' : 'tar',
            totalEntries,
            truncated,
            totalSize,
            entries,
          });
        }
      });
    };

    src.on('error', finish);
    stream.on('error', finish);
    stream.on('end', () => finish(null));
    stream.on('data', (chunk) => {
      if (settled) return;
      scannedBytes += chunk.length;
      if (scannedBytes > MAX_TAR_SCAN_BYTES) {
        truncated = true;
        finish(null);
        return;
      }
      buf = buf.length > 0 ? Buffer.concat([buf, chunk]) : chunk;

      try {
        while (!settled) {
          if (state === 'header') {
            if (buf.length < 512) break;
            const hdr = buf.subarray(0, 512);
            buf = buf.subarray(512);
            if (isZeroBlock(hdr)) {
              finish(null);
              return;
            }
            const rawName = readStringNullTerm(hdr, 0, 100);
            const prefix = readStringNullTerm(hdr, 345, 155);
            const rawSize = parseOctal(hdr, 124, 12);
            const mtimeSec = parseOctal(hdr, 136, 12);
            const typeFlag = String.fromCharCode(hdr[156] || 48);
            const padded = Math.ceil(rawSize / 512) * 512;
            padRemaining = padded - rawSize;

            if (typeFlag === 'L') {
              if (rawSize > MAX_TAR_META_BYTES) {
                finish(Object.assign(new Error('TAR GNU LongLink header exceeds 64KB limit'), { status: 413 }));
                return;
              }
              state = 'capture-longname';
              bytesRemaining = rawSize;
              captureChunks = [];
              continue;
            }
            if (typeFlag === 'g') {
              if (rawSize > MAX_TAR_META_BYTES) {
                finish(Object.assign(new Error('TAR PAX extended header exceeds 64KB limit'), { status: 413 }));
                return;
              }
              // Global PAX headers ('g') are handled separately from per-entry ('x') so they never pollute pendingPax.
              if (padded > 0) {
                state = 'skip';
                bytesRemaining = padded;
              }
              continue;
            }
            if (typeFlag === 'x') {
              if (rawSize > MAX_TAR_META_BYTES) {
                finish(Object.assign(new Error('TAR PAX extended header exceeds 64KB limit'), { status: 413 }));
                return;
              }
              state = 'capture-pax';
              bytesRemaining = rawSize;
              captureChunks = [];
              continue;
            }

            const combinedRaw = pendingPax?.path ??
              pendingLongName ??
              (prefix ? `${prefix}/${rawName}` : rawName);
            const effSize = resolveEffectiveTarSize(rawSize, pendingPax);
            const effPadded = Math.ceil(effSize / 512) * 512;
            pendingLongName = null;
            pendingPax = null;

            const normPath = normalizeArchiveEntryPath(combinedRaw);
            const isDir = typeFlag === '5' || combinedRaw.endsWith('/');
            const isRegular = typeFlag === '0' || typeFlag === '\0' || typeFlag === '';
            if (normPath && (isDir || isRegular)) {
              totalEntries += 1;
              if (!isDir) totalSize += effSize;
              if (entries.length < maxEntries) {
                const parts = normPath.split('/');
                entries.push({
                  path: normPath,
                  name: parts[parts.length - 1],
                  isDir,
                  size: isDir ? 0 : effSize,
                  compressedSize: isDir ? 0 : effSize,
                  modifiedAt: mtimeSec > 0 ? mtimeSec * 1000 : null,
                });
              } else {
                truncated = true;
              }
            }
            if (effPadded > 0) {
              state = 'skip';
              bytesRemaining = effPadded;
            }
          } else if (state === 'skip') {
            if (buf.length < bytesRemaining) {
              bytesRemaining -= buf.length;
              buf = Buffer.alloc(0);
              break;
            }
            buf = buf.subarray(bytesRemaining);
            bytesRemaining = 0;
            state = 'header';
          } else {
            // capture-longname or capture-pax
            const take = Math.min(buf.length, bytesRemaining);
            if (take > 0) {
              captureChunks.push(buf.subarray(0, take));
              buf = buf.subarray(take);
              bytesRemaining -= take;
            }
            if (bytesRemaining > 0) break;
            const captured = Buffer.concat(captureChunks);
            captureChunks = [];
            if (state === 'capture-longname') {
              pendingLongName = captured.toString('utf8').replace(/\0.*$/, '');
            } else {
              pendingPax = parsePaxRecords(captured);
            }
            if (padRemaining > 0) {
              state = 'skip';
              bytesRemaining = padRemaining;
              padRemaining = 0;
            } else {
              state = 'header';
            }
          }
        }
      } catch (err) {
        finish(err);
      }
    });
  });
}

async function extractTarEntry(fh, isGzip, targetPath, maxBytes) {
  return new Promise((resolve, reject) => {
    let settled = false;
    let buf = Buffer.alloc(0);
    let state = 'header';
    let bytesRemaining = 0;
    let padRemaining = 0;
    let captureChunks = [];
    let pendingLongName = null;
    let pendingPax = null;
    let matchedName = '';
    let scannedBytes = 0;

    const src = createFhReadStream(fh);
    const stream = isGzip ? src.pipe(createGunzip()) : src;

    const finish = (err, result = null) => {
      if (settled) return;
      settled = true;
      src.destroy();
      if (isGzip) stream.destroy();
      src.waitIdle().then(() => (err ? reject(err) : resolve(result)));
    };

    src.on('error', finish);
    stream.on('error', finish);
    stream.on('end', () => finish(null, null));
    stream.on('data', (chunk) => {
      if (settled) return;
      scannedBytes += chunk.length;
      if (scannedBytes > MAX_TAR_SCAN_BYTES) {
        finish(Object.assign(new Error('TAR archive exceeds 128MB streaming scan limit'), { status: 413 }));
        return;
      }
      buf = buf.length > 0 ? Buffer.concat([buf, chunk]) : chunk;

      try {
        while (!settled) {
          if (state === 'header') {
            if (buf.length < 512) break;
            const hdr = buf.subarray(0, 512);
            buf = buf.subarray(512);
            if (isZeroBlock(hdr)) {
              finish(null, null);
              return;
            }
            const rawName = readStringNullTerm(hdr, 0, 100);
            const prefix = readStringNullTerm(hdr, 345, 155);
            const rawSize = parseOctal(hdr, 124, 12);
            const typeFlag = String.fromCharCode(hdr[156] || 48);
            const padded = Math.ceil(rawSize / 512) * 512;
            padRemaining = padded - rawSize;

            if (typeFlag === 'L') {
              if (rawSize > MAX_TAR_META_BYTES) {
                finish(Object.assign(new Error('TAR GNU LongLink header exceeds 64KB limit'), { status: 413 }));
                return;
              }
              state = 'capture-longname';
              bytesRemaining = rawSize;
              captureChunks = [];
              continue;
            }
            if (typeFlag === 'g') {
              if (rawSize > MAX_TAR_META_BYTES) {
                finish(Object.assign(new Error('TAR PAX extended header exceeds 64KB limit'), { status: 413 }));
                return;
              }
              // Global PAX headers ('g') are handled separately from per-entry ('x') so they never pollute pendingPax.
              if (padded > 0) {
                state = 'skip';
                bytesRemaining = padded;
              }
              continue;
            }
            if (typeFlag === 'x') {
              if (rawSize > MAX_TAR_META_BYTES) {
                finish(Object.assign(new Error('TAR PAX extended header exceeds 64KB limit'), { status: 413 }));
                return;
              }
              state = 'capture-pax';
              bytesRemaining = rawSize;
              captureChunks = [];
              continue;
            }

            const combinedRaw = pendingPax?.path ??
              pendingLongName ??
              (prefix ? `${prefix}/${rawName}` : rawName);
            const effSize = resolveEffectiveTarSize(rawSize, pendingPax);
            const effPadded = Math.ceil(effSize / 512) * 512;
            pendingLongName = null;
            pendingPax = null;

            const normPath = normalizeArchiveEntryPath(combinedRaw);
            const isDir = typeFlag === '5' || combinedRaw.endsWith('/');
            const isRegular = !isDir && (typeFlag === '0' || typeFlag === '\0' || typeFlag === '');
            if (isRegular && normPath === targetPath) {
              if (effSize > maxBytes) {
                finish(Object.assign(new Error(`Archive entry exceeds ${Math.round(maxBytes / (1024 * 1024))}MB preview limit`), { status: 413 }));
                return;
              }
              const parts = normPath.split('/');
              matchedName = parts[parts.length - 1];
              if (effSize === 0) {
                finish(null, { bytes: Buffer.alloc(0), size: 0, name: matchedName });
                return;
              }
              state = 'capture-target';
              bytesRemaining = effSize;
              captureChunks = [];
              continue;
            }
            if (effPadded > 0) {
              state = 'skip';
              bytesRemaining = effPadded;
            }
          } else if (state === 'skip') {
            if (buf.length < bytesRemaining) {
              bytesRemaining -= buf.length;
              buf = Buffer.alloc(0);
              break;
            }
            buf = buf.subarray(bytesRemaining);
            bytesRemaining = 0;
            state = 'header';
          } else {
            const take = Math.min(buf.length, bytesRemaining);
            if (take > 0) {
              captureChunks.push(buf.subarray(0, take));
              buf = buf.subarray(take);
              bytesRemaining -= take;
            }
            if (bytesRemaining > 0) break;
            const captured = Buffer.concat(captureChunks);
            captureChunks = [];
            if (state === 'capture-target') {
              finish(null, { bytes: captured, size: captured.length, name: matchedName });
              return;
            }
            if (state === 'capture-longname') {
              pendingLongName = captured.toString('utf8').replace(/\0.*$/, '');
            } else {
              pendingPax = parsePaxRecords(captured);
            }
            if (padRemaining > 0) {
              state = 'skip';
              bytesRemaining = padRemaining;
              padRemaining = 0;
            } else {
              state = 'header';
            }
          }
        }
      } catch (err) {
        finish(err);
      }
    });
  });
}

function readGzipInnerFilename(filePath, header) {
  // RFC 1952 FNAME flag (bit 3 = 0x08)
  if (header.length > 10 && (header[3] & 0x08) !== 0) {
    let pos = 10;
    if ((header[3] & 0x04) !== 0 && pos + 2 <= header.length) {
      pos += 2 + header.readUInt16LE(pos);
    }
    const nul = header.indexOf(0, pos);
    if (nul > pos) {
      const candidate = normalizeArchiveEntryPath(header.subarray(pos, nul).toString('utf8'));
      if (candidate) return candidate;
    }
  }
  const base = basename(filePath);
  return base.toLowerCase().endsWith('.gz') && base.length > 3
    ? base.slice(0, -3)
    : `${base}.out`;
}

function gunzipBounded(fh, maxBytes) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let settled = false;
    const src = createFhReadStream(fh);
    const gz = createGunzip();
    const finish = (err, buf) => {
      if (settled) return;
      settled = true;
      src.destroy();
      gz.destroy();
      src.waitIdle().then(() => (err ? reject(err) : resolve(buf)));
    };
    src.on('error', finish);
    gz.on('error', finish);
    gz.on('data', (chunk) => {
      total += chunk.length;
      if (total > maxBytes) {
        finish(Object.assign(new Error(`Decompressed gzip exceeds ${Math.round(maxBytes / (1024 * 1024))}MB preview limit`), { status: 413 }));
        return;
      }
      chunks.push(chunk);
    });
    gz.on('end', () => finish(null, Buffer.concat(chunks, total)));
    src.pipe(gz);
  });
}

function inflateRawBounded(compressedBuf, maxBytes) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let settled = false;
    const inf = createInflateRaw();
    const finish = (err, buf) => {
      if (settled) return;
      settled = true;
      inf.destroy();
      if (err) reject(err);
      else resolve(buf);
    };
    inf.on('error', finish);
    inf.on('data', (chunk) => {
      total += chunk.length;
      if (total > maxBytes) {
        finish(Object.assign(new Error(`Archive entry exceeds ${Math.round(maxBytes / (1024 * 1024))}MB preview limit`), { status: 413 }));
        return;
      }
      chunks.push(chunk);
    });
    inf.on('end', () => finish(null, Buffer.concat(chunks, total)));
    inf.end(compressedBuf);
  });
}

export async function listArchiveFile(filePath, { maxEntries = DEFAULT_MAX_ENTRIES } = {}) {
  const { fh, size } = await openRegularArchiveFile(filePath);
  try {
    const { kind, header } = await detectArchiveKind(fh, size, filePath);
    if (kind === 'zip') {
      const { totalEntries, records, truncated: cdTruncated } = await parseZipCentralDirectory(fh, size);
      let totalSize = 0;
      let totalCompressedSize = 0;
      for (const r of records) {
        totalSize += r.size;
        totalCompressedSize += r.compressedSize;
      }
      const truncated = cdTruncated || records.length > maxEntries;
      const entries = (records.length > maxEntries ? records.slice(0, maxEntries) : records).map(
        ({ localHeaderOffset: _offset, ...rest }) => rest,
      );
      return {
        format: 'zip',
        archiveBytes: size,
        totalEntries: Math.max(totalEntries, records.length),
        truncated,
        totalSize,
        totalCompressedSize,
        entries,
      };
    }
    if (kind === 'tar' || kind === 'tar.gz') {
      const listed = await listTarArchive(fh, kind === 'tar.gz', maxEntries);
      return {
        ...listed,
        archiveBytes: size,
        totalCompressedSize: size,
      };
    }
    if (kind === 'gzip') {
      const innerName = readGzipInnerFilename(filePath, header);
      // Read RFC 1952 ISIZE trailer (last 4 bytes mod 2^32) for uncompressed size hint.
      let isize = size;
      if (size >= 4) {
        const tail = await readExactAt(fh, 4, size - 4);
        if (tail.length === 4) isize = tail.readUInt32LE(0);
      }
      return {
        format: 'gzip',
        archiveBytes: size,
        totalEntries: 1,
        truncated: false,
        totalSize: isize,
        totalCompressedSize: size,
        entries: [
          {
            path: innerName,
            name: basename(innerName),
            isDir: false,
            size: isize,
            compressedSize: size,
            modifiedAt: null,
          },
        ],
      };
    }
    return {
      format: 'unsupported',
      archiveBytes: size,
      totalEntries: 0,
      truncated: false,
      totalSize: 0,
      totalCompressedSize: size,
      entries: [],
    };
  } finally {
    await fh.close().catch(ignoreCleanupError);
  }
}

export async function readArchiveEntry(
  filePath,
  rawEntryPath,
  { maxBytes = DEFAULT_MAX_EXTRACT_BYTES } = {},
) {
  const targetPath = normalizeArchiveEntryPath(rawEntryPath);
  if (!targetPath) {
    throw Object.assign(new Error('Invalid archive entry path'), { status: 400 });
  }
  const { fh, size } = await openRegularArchiveFile(filePath);
  try {
    const { kind, header } = await detectArchiveKind(fh, size, filePath);
    if (kind === 'zip') {
      const { records } = await parseZipCentralDirectory(fh, size);
      const entry = records.find((r) => !r.isDir && r.path === targetPath);
      if (!entry) {
        throw Object.assign(new Error(`Entry "${targetPath}" not found in ZIP archive`), { status: 404 });
      }
      if (entry.encrypted) {
        throw Object.assign(new Error('Encrypted ZIP entry cannot be previewed'), { status: 422 });
      }
      const maxCompressedBytes = entry.method === 0 ? maxBytes : Math.max(maxBytes * 2, 32 * 1024 * 1024);
      if (entry.size > maxBytes || entry.compressedSize > maxCompressedBytes) {
        throw Object.assign(new Error(`Archive entry exceeds ${Math.round(maxBytes / (1024 * 1024))}MB preview limit`), { status: 413 });
      }
      if (entry.method !== 0 && entry.method !== 8) {
        throw Object.assign(new Error(`Unsupported ZIP compression method (${entry.method})`), { status: 422 });
      }
      if (
        !Number.isSafeInteger(entry.localHeaderOffset) ||
        entry.localHeaderOffset < 0 ||
        entry.localHeaderOffset + 30 > size
      ) {
        throw Object.assign(new Error('ZIP local file header offset out of bounds'), { status: 422 });
      }
      const localHdr = await readExactAt(fh, 30, entry.localHeaderOffset);
      if (localHdr.length !== 30) {
        throw Object.assign(new Error('Truncated ZIP local file header'), { status: 422 });
      }
      if (
        localHdr[0] !== 0x50 ||
        localHdr[1] !== 0x4b ||
        localHdr[2] !== 0x03 ||
        localHdr[3] !== 0x04
      ) {
        throw Object.assign(new Error('Corrupt ZIP local file header'), { status: 422 });
      }
      const localNameLen = localHdr.readUInt16LE(26);
      const localExtraLen = localHdr.readUInt16LE(28);
      const dataOffset = entry.localHeaderOffset + 30 + localNameLen + localExtraLen;
      if (dataOffset + entry.compressedSize > size) {
        throw Object.assign(new Error('ZIP entry data exceeds archive bounds'), { status: 422 });
      }
      const compressed = await readExactAt(fh, entry.compressedSize, dataOffset);
      if (compressed.length !== entry.compressedSize) {
        throw Object.assign(new Error('Truncated ZIP entry data'), { status: 422 });
      }
      const bytes = entry.method === 0
        ? compressed
        : await inflateRawBounded(compressed, maxBytes);
      return { bytes, size: bytes.length, name: entry.name };
    }
    if (kind === 'tar' || kind === 'tar.gz') {
      const extracted = await extractTarEntry(fh, kind === 'tar.gz', targetPath, maxBytes);
      if (!extracted) {
        throw Object.assign(new Error(`Entry "${targetPath}" not found in TAR archive`), { status: 404 });
      }
      return extracted;
    }
    if (kind === 'gzip') {
      const innerName = readGzipInnerFilename(filePath, header);
      const bytes = await gunzipBounded(fh, maxBytes);
      return { bytes, size: bytes.length, name: basename(innerName) };
    }
    throw Object.assign(new Error('Unsupported archive format for inline extraction'), { status: 422 });
  } finally {
    await fh.close().catch(ignoreCleanupError);
  }
}

export function isSupportedArchiveFilename(name) {
  const lower = String(name || '').toLowerCase();
  return lower.endsWith('.zip') ||
    lower.endsWith('.tar') ||
    lower.endsWith('.tar.gz') ||
    lower.endsWith('.tgz') ||
    lower.endsWith('.gz') ||
    lower.endsWith('.jar') ||
    lower.endsWith('.apk') ||
    lower.endsWith('.aab') ||
    lower.endsWith('.ipa') ||
    lower.endsWith('.whl') ||
    lower.endsWith('.epub') ||
    lower.endsWith('.vsix') ||
    lower.endsWith('.nupkg') ||
    lower.endsWith('.gbag');
}

// Keep sync helpers exported for potential tests
export { gunzipSync, inflateRawSync, stat };
