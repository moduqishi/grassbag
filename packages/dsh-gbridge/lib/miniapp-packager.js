import { createHash } from 'node:crypto';
import { deflateRawSync } from 'node:zlib';

export const PACKAGE_LIMITS = Object.freeze({
  maxZipBytes: 16 * 1024 * 1024,
  maxFileBytes: 2 * 1024 * 1024,
  maxUnpackedBytes: 32 * 1024 * 1024,
  maxFiles: 1024,
});

const UNSAFE_CHAR_RE = /[:\\\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]/;
const CRC_TABLE = new Uint32Array(256);
for (let i = 0; i < 256; i++) {
  let c = i;
  for (let k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
  CRC_TABLE[i] = c >>> 0;
}

export function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

function isSafeArchivePath(p) {
  if (typeof p !== 'string' || !p || p.length > 1024 || p.startsWith('/') || UNSAFE_CHAR_RE.test(p)) return false;
  return p.split('/').every((seg) => seg.length > 0 && seg !== '.' && seg !== '..');
}

function fail(code, error) {
  return { ok: false, code, error };
}

export function packageMiniAppFiles({ files, entryFile } = {}) {
  if (!files || typeof files !== 'object' || Array.isArray(files)) {
    return fail('INVALID_FILES', 'files 必须是路径到内容的映射对象');
  }
  const keys = Object.keys(files).sort();
  if (keys.length === 0) return fail('EMPTY_FILES', '至少需要一个文件才能打包');
  if (keys.length > PACKAGE_LIMITS.maxFiles) {
    return fail('TOO_MANY_FILES', `文件数量超出上限（${keys.length} > ${PACKAGE_LIMITS.maxFiles}）`);
  }

  const seenLower = new Set();
  const records = [];
  let unpackedBytes = 0;
  let manifest = null;

  for (const relPath of keys) {
    if (!isSafeArchivePath(relPath)) {
      return fail('UNSAFE_PATH', `非法文件路径（禁止绝对路径、.. 越界或控制字符）：${relPath}`);
    }
    const lower = relPath.toLowerCase();
    if (seenLower.has(lower)) {
      return fail('DUPLICATE_PATH', `存在大小写冲突的重复路径：${relPath}`);
    }
    seenLower.add(lower);

    const val = files[relPath];
    let raw;
    if (typeof val === 'string') raw = Buffer.from(val, 'utf8');
    else if (Buffer.isBuffer(val)) raw = val;
    else if (val instanceof Uint8Array) raw = Buffer.from(val.buffer, val.byteOffset, val.byteLength);
    else return fail('INVALID_CONTENT', `文件内容必须是字符串或字节数组：${relPath}`);

    if (raw.length > PACKAGE_LIMITS.maxFileBytes) {
      return fail('FILE_TOO_LARGE', `单文件超过 2 MiB 上限：${relPath} (${raw.length} bytes)`);
    }
    unpackedBytes += raw.length;
    if (unpackedBytes > PACKAGE_LIMITS.maxUnpackedBytes) {
      return fail('UNPACKED_TOO_LARGE', `解包总大小超过 32 MiB 上限 (${unpackedBytes} bytes)`);
    }

    if (lower === 'script.json') {
      try {
        const parsed = JSON.parse(raw.toString('utf8'));
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
          return fail('INVALID_MANIFEST', 'script.json 必须是 JSON 对象');
        }
        manifest = parsed;
      } catch (err) {
        return fail('INVALID_MANIFEST', `script.json 解析失败：${err.message}`);
      }
    }

    const deflated = raw.length > 0 ? deflateRawSync(raw, { level: 6 }) : raw;
    const useDeflate = deflated.length < raw.length;
    records.push({
      nameBuf: Buffer.from(relPath, 'utf8'),
      method: useDeflate ? 8 : 0,
      crc: crc32(raw),
      comp: useDeflate ? deflated : raw,
      size: raw.length,
    });
  }

  const resolvedEntry = entryFile || (typeof manifest?.entryFile === 'string' && manifest.entryFile) || 'index.tsx';
  if (entryFile !== undefined) {
    if (!isSafeArchivePath(entryFile)) return fail('UNSAFE_PATH', `非法入口路径：${entryFile}`);
    if (!Object.prototype.hasOwnProperty.call(files, entryFile)) {
      return fail('MISSING_ENTRY_FILE', `找不到入口文件：${entryFile}`);
    }
  } else if (manifest?.entryFile && !Object.prototype.hasOwnProperty.call(files, manifest.entryFile)) {
    return fail('MISSING_ENTRY_FILE', `script.json 声明的入口文件不存在：${manifest.entryFile}`);
  }

  const dosTime = 0;
  const dosDate = ((2026 - 1980) << 9) | (1 << 5) | 1;
  const flags = 0x0800; // UTF-8 filename
  const extAttr = (0o100644 << 16) >>> 0;
  const localParts = [];
  const cdParts = [];
  let offset = 0;

  for (const r of records) {
    const lfh = Buffer.alloc(30);
    lfh.writeUInt32LE(0x04034b50, 0);
    lfh.writeUInt16LE(20, 4);
    lfh.writeUInt16LE(flags, 6);
    lfh.writeUInt16LE(r.method, 8);
    lfh.writeUInt16LE(dosTime, 10);
    lfh.writeUInt16LE(dosDate, 12);
    lfh.writeUInt32LE(r.crc, 14);
    lfh.writeUInt32LE(r.comp.length, 18);
    lfh.writeUInt32LE(r.size, 22);
    lfh.writeUInt16LE(r.nameBuf.length, 26);
    lfh.writeUInt16LE(0, 28);
    localParts.push(lfh, r.nameBuf, r.comp);

    const cdh = Buffer.alloc(46);
    cdh.writeUInt32LE(0x02014b50, 0);
    cdh.writeUInt16LE(0x0314, 4);
    cdh.writeUInt16LE(20, 6);
    cdh.writeUInt16LE(flags, 8);
    cdh.writeUInt16LE(r.method, 10);
    cdh.writeUInt16LE(dosTime, 12);
    cdh.writeUInt16LE(dosDate, 14);
    cdh.writeUInt32LE(r.crc, 16);
    cdh.writeUInt32LE(r.comp.length, 20);
    cdh.writeUInt32LE(r.size, 24);
    cdh.writeUInt16LE(r.nameBuf.length, 28);
    cdh.writeUInt16LE(0, 30);
    cdh.writeUInt16LE(0, 32);
    cdh.writeUInt16LE(0, 34);
    cdh.writeUInt16LE(0, 36);
    cdh.writeUInt32LE(extAttr, 38);
    cdh.writeUInt32LE(offset, 42);
    cdParts.push(cdh, r.nameBuf);

    offset += 30 + r.nameBuf.length + r.comp.length;
  }

  const cdBuf = Buffer.concat(cdParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(records.length, 8);
  eocd.writeUInt16LE(records.length, 10);
  eocd.writeUInt32LE(cdBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);

  const zipBuffer = Buffer.concat([...localParts, cdBuf, eocd]);
  if (zipBuffer.length > PACKAGE_LIMITS.maxZipBytes) {
    return fail('ZIP_TOO_LARGE', `压缩包超过 16 MiB 上限 (${zipBuffer.length} bytes)`);
  }

  return {
    ok: true,
    zipBuffer,
    sha256: createHash('sha256').update(zipBuffer).digest('hex'),
    bytes: zipBuffer.length,
    unpackedBytes,
    fileCount: records.length,
    entryFile: resolvedEntry,
    manifest,
  };
}
