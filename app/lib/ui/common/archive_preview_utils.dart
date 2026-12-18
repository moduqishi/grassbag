import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'archive_zlib.dart';

/// Single entry inside a ZIP / TAR / TAR.GZ / GZIP archive.
class ArchiveEntry {
  const ArchiveEntry({
    required this.path,
    required this.name,
    required this.isDir,
    required this.size,
    required this.compressedSize,
    this.modifiedAtMs,
    this.encrypted = false,
  });

  final String path;
  final String name;
  final bool isDir;
  final int size;
  final int compressedSize;
  final int? modifiedAtMs;
  final bool encrypted;

  factory ArchiveEntry.fromJson(Map<String, dynamic> json) {
    final path = (json['path'] ?? '').toString();
    final parts = path.split('/').where((s) => s.isNotEmpty).toList();
    final name = (json['name'] ?? (parts.isNotEmpty ? parts.last : path)).toString();
    return ArchiveEntry(
      path: path,
      name: name,
      isDir: json['isDir'] == true,
      size: (json['size'] as num?)?.toInt() ?? 0,
      compressedSize: (json['compressedSize'] as num?)?.toInt() ?? 0,
      modifiedAtMs: (json['modifiedAt'] as num?)?.toInt(),
      encrypted: json['encrypted'] == true,
    );
  }
}

/// Parsed archive listing returned by either `dsh-gbridge` or pure-Dart in-memory parser.
class ArchiveListing {
  const ArchiveListing({
    required this.format,
    required this.archiveBytes,
    required this.totalEntries,
    required this.truncated,
    required this.totalSize,
    required this.totalCompressedSize,
    required this.entries,
    this.unsupportedReason,
  });

  /// `zip`, `tar`, `tar.gz`, `gzip`, `7z`, `rar`, `unsupported`
  final String format;
  final int archiveBytes;
  final int totalEntries;
  final bool truncated;
  final int totalSize;
  final int totalCompressedSize;
  final List<ArchiveEntry> entries;
  final String? unsupportedReason;

  bool get isSupported =>
      format == 'zip' || format == 'tar' || format == 'tar.gz' || format == 'gzip';

  String get formatLabel => switch (format) {
        'zip' => 'ZIP',
        'tar' => 'TAR',
        'tar.gz' => 'TAR.GZ',
        'gzip' => 'GZIP',
        '7z' => '7-ZIP',
        'rar' => 'RAR',
        _ => 'ARCHIVE',
      };

  factory ArchiveListing.fromJson(Map<String, dynamic> json) {
    final rawEntries = json['entries'];
    final entries = <ArchiveEntry>[];
    if (rawEntries is List) {
      for (final item in rawEntries) {
        if (item is Map) {
          entries.add(ArchiveEntry.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return ArchiveListing(
      format: (json['format'] ?? 'unsupported').toString(),
      archiveBytes: (json['archiveBytes'] as num?)?.toInt() ?? 0,
      totalEntries: (json['totalEntries'] as num?)?.toInt() ?? entries.length,
      truncated: json['truncated'] == true,
      totalSize: (json['totalSize'] as num?)?.toInt() ?? 0,
      totalCompressedSize: (json['totalCompressedSize'] as num?)?.toInt() ?? 0,
      entries: entries,
    );
  }
}

String _normalizeArchiveEntryPath(String rawPath) {
  var cleaned = rawPath.replaceAll('\\', '/');
  final nulIdx = cleaned.indexOf('\x00');
  if (nulIdx >= 0) cleaned = cleaned.substring(0, nulIdx);
  cleaned = cleaned.replaceFirst(RegExp(r'^\.\/+'), '').replaceFirst(RegExp(r'^/+'), '');
  final parts = cleaned.split('/').where((p) => p.isNotEmpty && p != '.').toList();
  if (parts.any((p) => p == '..')) return '';
  return parts.join('/');
}

const int _kMaxSafeArchiveInt = 0x001FFFFFFFFFFFFF; // 2^53 - 1 (safe on 64-bit VM & JS)
const int _kMaxTarMtimeSeconds = 8640000000000;
const int _kMaxXlsxSheets = 32;
const int _kMaxPptxSlides = 120;
const int _kMaxXmlIndentDepth = 48;
const int _kMaxPrettyXmlOutputChars = 2 * 1024 * 1024;
final List<String> _kXmlIndents = List<String>.generate(
  _kMaxXmlIndentDepth + 1,
  (d) => '  ' * d,
  growable: false,
);

int _readU16LE(Uint8List b, int off) => b[off] | (b[off + 1] << 8);

int _readU32LE(Uint8List b, int off) =>
    (b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24)) & 0xFFFFFFFF;

int _readU64LE(Uint8List b, int off) {
  if (off < 0 || off + 8 > b.length) return -1;
  final lo = _readU32LE(b, off);
  final hi = _readU32LE(b, off + 4);
  // Reject negative signed 64-bit values and anything above 2^53 - 1 to avoid overflow.
  if (hi > 0x001FFFFF) return -1;
  return hi * 4294967296 + lo;
}

int _tarPaddedSize(int size) {
  if (size < 0 || size > _kMaxSafeArchiveInt - 511) return -1;
  return ((size + 511) ~/ 512) * 512;
}

int _parseNonNegativeDecimal(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return -1;
  var val = 0;
  for (var i = 0; i < s.length; i++) {
    final cu = s.codeUnitAt(i);
    if (cu < 0x30 || cu > 0x39) return -1;
    final digit = cu - 0x30;
    if (val > (_kMaxSafeArchiveInt - digit) ~/ 10) return -1;
    val = val * 10 + digit;
  }
  return val;
}

int? _dosDateTimeToMs(int dosTime, int dosDate) {
  if (dosDate == 0) return null;
  final year = ((dosDate >> 9) & 0x7f) + 1980;
  final month = (dosDate >> 5) & 0x0f;
  final day = dosDate & 0x1f;
  final hour = (dosTime >> 11) & 0x1f;
  final minute = (dosTime >> 5) & 0x3f;
  final second = (dosTime & 0x1f) * 2;
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;
  return DateTime.utc(year, month, day, hour, minute, second).millisecondsSinceEpoch;
}

class _ZipInternalRecord {
  const _ZipInternalRecord({
    required this.entry,
    required this.method,
    required this.localHeaderOffset,
    required this.crc,
    required this.rawName,
    required this.flags,
  });

  final ArchiveEntry entry;
  final int method;
  final int localHeaderOffset;
  final int crc;
  final String rawName;
  final int flags;
}

bool _isZipMagic(Uint8List b) =>
    b.length >= 4 &&
    b[0] == 0x50 &&
    b[1] == 0x4B &&
    (b[2] == 0x03 || b[2] == 0x05 || b[2] == 0x07) &&
    (b[3] == 0x04 || b[3] == 0x06 || b[3] == 0x08);

bool _isGzipMagic(Uint8List b) => b.length >= 2 && b[0] == 0x1F && b[1] == 0x8B;

bool _is7zMagic(Uint8List b) =>
    b.length >= 6 &&
    b[0] == 0x37 &&
    b[1] == 0x7A &&
    b[2] == 0xBC &&
    b[3] == 0xAF &&
    b[4] == 0x27 &&
    b[5] == 0x1C;

bool _isRarMagic(Uint8List b) =>
    b.length >= 7 &&
    b[0] == 0x52 &&
    b[1] == 0x61 &&
    b[2] == 0x72 &&
    b[3] == 0x21 &&
    b[4] == 0x1A &&
    b[5] == 0x07;

bool _looksLikeTarHeader(Uint8List b) {
  if (b.length < 512) return false;
  // Standard ustar magic at offset 257: "ustar"
  if (b[257] == 0x75 &&
      b[258] == 0x73 &&
      b[259] == 0x74 &&
      b[260] == 0x61 &&
      b[261] == 0x72) {
    return true;
  }
  // Check header checksum on block 0 for legacy v7 tar
  final stored = _parseTarOctal(b, 148, 8);
  if (stored <= 0) return false;
  var sum = 0;
  for (var i = 0; i < 512; i++) {
    sum += (i >= 148 && i < 156) ? 0x20 : b[i];
  }
  return sum == stored;
}

int _parseTarOctal(Uint8List b, int start, int len) {
  if (start < 0 || len < 0 || start + len > b.length) return -1;
  if (len == 0) return 0;
  if ((b[start] & 0x80) != 0) {
    // GNU base-256 big-endian extension: bit 6 (0x40) is the sign bit.
    if ((b[start] & 0x40) != 0) return -1;
    var val = b[start] & 0x7F;
    for (var i = 1; i < len; i++) {
      final byte = b[start + i];
      if (val > (_kMaxSafeArchiveInt - byte) ~/ 256) return -1;
      val = (val * 256) + byte;
    }
    return val;
  }
  final sb = StringBuffer();
  for (var i = 0; i < len; i++) {
    final c = b[start + i];
    if (c == 0) break;
    sb.writeCharCode(c);
  }
  final s = sb.toString().trim();
  if (s.isEmpty) return 0;
  var val = 0;
  for (var i = 0; i < s.length; i++) {
    final cu = s.codeUnitAt(i);
    if (cu < 0x30 || cu > 0x37) return -1;
    final digit = cu - 0x30;
    if (val > (_kMaxSafeArchiveInt - digit) ~/ 8) return -1;
    val = (val * 8) + digit;
  }
  return val;
}

String _readTarString(Uint8List b, int start, int len) {
  if (start >= b.length) return '';
  final end = math.min(start + len, b.length);
  var nul = end;
  for (var i = start; i < end; i++) {
    if (b[i] == 0) {
      nul = i;
      break;
    }
  }
  return utf8.decode(Uint8List.sublistView(b, start, nul), allowMalformed: true);
}

bool _isZeroTarBlock(Uint8List b, int off) {
  final end = math.min(off + 512, b.length);
  for (var i = off; i < end; i++) {
    if (b[i] != 0) return false;
  }
  return true;
}

Map<String, String> _parsePaxRecords(Uint8List slice) {
  final out = <String, String>{};
  final n = slice.length;
  var i = 0;
  while (i < n) {
    var sp = i;
    while (sp < n && slice[sp] != 0x20) {
      sp++;
    }
    if (sp >= n || sp == i) break;

    var len = 0;
    var validLen = true;
    final remaining = n - i;
    for (var j = i; j < sp; j++) {
      final b = slice[j];
      if (b < 0x30 || b > 0x39) {
        validLen = false;
        break;
      }
      final digit = b - 0x30;
      if (len > (remaining - digit) ~/ 10) {
        validLen = false;
        break;
      }
      len = len * 10 + digit;
    }
    final prefixLen = sp - i;
    if (!validLen || len <= prefixLen || len > remaining) break;

    final recStart = sp + 1;
    final recEnd = i + len;
    var bodyEnd = recEnd;
    if (bodyEnd > recStart && slice[bodyEnd - 1] == 0x0A) {
      bodyEnd--;
    }

    var eq = -1;
    for (var j = recStart; j < bodyEnd; j++) {
      if (slice[j] == 0x3D) {
        eq = j;
        break;
      }
    }
    if (eq > recStart) {
      final key = utf8.decode(Uint8List.sublistView(slice, recStart, eq), allowMalformed: true);
      final val = utf8.decode(Uint8List.sublistView(slice, eq + 1, bodyEnd), allowMalformed: true);
      out[key] = val;
    }
    i = recEnd;
  }
  return out;
}

List<_ZipInternalRecord>? _parseZipCentralDirectory(Uint8List b, {bool forImport = false}) {
  if (b.length < 22) return null;
  final minOff = math.max(0, b.length - (65535 + 22));
  var eocdOff = -1;
  for (var i = b.length - 22; i >= minOff; i--) {
    if (b[i] == 0x50 && b[i + 1] == 0x4B && b[i + 2] == 0x05 && b[i + 3] == 0x06) {
      final commentLen = _readU16LE(b, i + 20);
      if (i + 22 + commentLen == b.length) {
        eocdOff = i;
        break;
      }
    }
  }
  if (eocdOff < 0) return null;

  var cdSize = _readU32LE(b, eocdOff + 12);
  var cdOff = _readU32LE(b, eocdOff + 16);

  // Check ZIP64 EOCD Locator immediately before EOCD (20 bytes)
  if ((cdSize == 0xFFFFFFFF || cdOff == 0xFFFFFFFF) && eocdOff >= 20) {
    final locOff = eocdOff - 20;
    if (b[locOff] == 0x50 &&
        b[locOff + 1] == 0x4B &&
        b[locOff + 2] == 0x06 &&
        b[locOff + 3] == 0x07) {
      final z64Off = _readU64LE(b, locOff + 8);
      if (z64Off >= 0 &&
          z64Off <= b.length - 56 &&
          b[z64Off] == 0x50 &&
          b[z64Off + 1] == 0x4B &&
          b[z64Off + 2] == 0x06 &&
          b[z64Off + 3] == 0x06) {
        cdSize = _readU64LE(b, z64Off + 40);
        cdOff = _readU64LE(b, z64Off + 48);
      }
    }
  }

  if (cdOff < 0 || cdSize < 0 || cdOff > b.length || cdSize > b.length - cdOff) return null;
  if (forImport &&
      (cdOff + cdSize != eocdOff ||
          _readU16LE(b, eocdOff + 4) != 0 ||
          _readU16LE(b, eocdOff + 6) != 0 ||
          _readU16LE(b, eocdOff + 8) != _readU16LE(b, eocdOff + 10))) {
    throw const FormatException('不支持分卷或异常的 ZIP 目录');
  }
  final seen = <String>{};
  var total = 0;
  final out = <_ZipInternalRecord>[];
  var pos = cdOff;
  final end = cdOff + cdSize;
  while (pos + 46 <= end) {
    if (b[pos] != 0x50 || b[pos + 1] != 0x4B || b[pos + 2] != 0x01 || b[pos + 3] != 0x02) {
      break;
    }
    final flags = _readU16LE(b, pos + 8);
    final method = _readU16LE(b, pos + 10);
    final modTime = _readU16LE(b, pos + 12);
    final modDate = _readU16LE(b, pos + 14);
    var compSize = _readU32LE(b, pos + 20);
    var uncompSize = _readU32LE(b, pos + 24);
    final nameLen = _readU16LE(b, pos + 28);
    final extraLen = _readU16LE(b, pos + 30);
    final commentLen = _readU16LE(b, pos + 32);
    var localOff = _readU32LE(b, pos + 42);

    final nextPos = pos + 46 + nameLen + extraLen + commentLen;
    if (nextPos > b.length || (forImport && nextPos > end)) break;
    if (forImport && (out.length >= 1024 || nameLen == 0 || nameLen > 1024)) {
      throw const FormatException('文件数超过 1024 或路径长度异常');
    }

    final rawName = utf8.decode(
      Uint8List.sublistView(b, pos + 46, pos + 46 + nameLen),
      allowMalformed: !forImport,
    );

    // Parse ZIP64 extra field (header ID 0x0001) if needed
    if (compSize == 0xFFFFFFFF || uncompSize == 0xFFFFFFFF || localOff == 0xFFFFFFFF) {
      var ex = pos + 46 + nameLen;
      final exEnd = ex + extraLen;
      while (ex + 4 <= exEnd) {
        final hdrId = _readU16LE(b, ex);
        final fieldLen = _readU16LE(b, ex + 2);
        ex += 4;
        if (ex + fieldLen > exEnd) break;
        if (hdrId == 0x0001) {
          var cursor = ex;
          if (uncompSize == 0xFFFFFFFF && cursor + 8 <= ex + fieldLen) {
            uncompSize = _readU64LE(b, cursor);
            cursor += 8;
          }
          if (compSize == 0xFFFFFFFF && cursor + 8 <= ex + fieldLen) {
            compSize = _readU64LE(b, cursor);
            cursor += 8;
          }
          if (localOff == 0xFFFFFFFF && cursor + 8 <= ex + fieldLen) {
            localOff = _readU64LE(b, cursor);
          }
          break;
        }
        ex += fieldLen;
      }
    }

    final isDir = rawName.endsWith('/') || rawName.endsWith('\\');
    final norm = _normalizeArchiveEntryPath(rawName);
    if (forImport) {
      final kind = (_readU32LE(b, pos + 38) >> 16) & 0xf000;
      if (kind != 0 && kind != 0x8000 && kind != 0x4000) {
        throw const FormatException('压缩包含链接或非常规文件');
      }
      if ((flags & 0x2041) != 0 || (method != 0 && method != 8)) {
        throw const FormatException('不支持加密或非常规压缩方式，请导出未加密的 ZIP 源码包');
      }
      if (norm.isEmpty ||
          rawName.startsWith('/') ||
          rawName.startsWith('\\') ||
          RegExp(r'[:\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]').hasMatch(rawName) ||
          !seen.add(norm.toLowerCase())) {
        throw const FormatException('压缩包含不安全或重复路径');
      }
      if (uncompSize < 0 ||
          compSize < 0 ||
          localOff < 0 ||
          localOff > cdOff - 30 ||
          uncompSize > 2 * 1024 * 1024 ||
          (isDir && uncompSize != 0)) {
        throw const FormatException('文件大小异常，单文件上限 2 MiB，解包总计上限 32 MiB');
      }
      final localHeaderEnd =
          localOff + 30 + _readU16LE(b, localOff + 26) + _readU16LE(b, localOff + 28);
      if (localHeaderEnd > cdOff || compSize > cdOff - localHeaderEnd) {
        throw const FormatException('文件大小异常，单文件上限 2 MiB，解包总计上限 32 MiB');
      }
      total += uncompSize;
      if (total > 32 * 1024 * 1024) {
        throw const FormatException('文件大小异常，单文件上限 2 MiB，解包总计上限 32 MiB');
      }
    } else if (uncompSize < 0 || compSize < 0 || localOff < 0) {
      pos = nextPos;
      continue;
    }
    if (norm.isNotEmpty) {
      final parts = norm.split('/');
      out.add(
        _ZipInternalRecord(
          entry: ArchiveEntry(
            path: norm,
            name: parts.last,
            isDir: isDir,
            size: isDir ? 0 : uncompSize,
            compressedSize: isDir ? 0 : compSize,
            modifiedAtMs: _dosDateTimeToMs(modTime, modDate),
            encrypted: (flags & 0x01) != 0,
          ),
          method: method,
          localHeaderOffset: localOff,
          crc: _readU32LE(b, pos + 16),
          rawName: rawName,
          flags: flags,
        ),
      );
    }
    pos = nextPos;
  }
  if (forImport && (pos != end || out.length != _readU16LE(b, eocdOff + 10))) {
    throw const FormatException('压缩包目录不完整');
  }
  return out;
}

/// A fail-closed in-memory import path. Unlike best-effort file previews it
/// validates every member before returning anything. Never writes to disk.
Map<String, Uint8List> readCheckedScriptZip(Uint8List bytes,
    {required int Function(Uint8List) crc32, int maxTotal = 32 * 1024 * 1024}) {
  if (bytes.length > 16 * 1024 * 1024) throw const FormatException('压缩包上限 16 MiB');
  final records = _parseZipCentralDirectory(bytes, forImport: true);
  if (records == null || records.isEmpty) throw const FormatException('ZIP 为空或已损坏');
  final output = <String, Uint8List>{};
  final expanded = records.fold<int>(0, (sum, r) => sum + r.entry.size);
  if (expanded > maxTotal) throw const FormatException('合集解包总计超过 32 MiB');
  final sorted = records.toList()
    ..sort((a, b) => a.localHeaderOffset.compareTo(b.localHeaderOffset));
  var end = 0;
  for (final record in sorted) {
    final e = record.entry;
    final off = record.localHeaderOffset;
    if (off < end ||
        off < 0 ||
        off > bytes.length - 30 ||
        _readU32LE(bytes, off) != 0x04034b50 ||
        _readU16LE(bytes, off + 6) != record.flags ||
        _readU16LE(bytes, off + 8) != record.method) {
      throw const FormatException('ZIP 文件头与目录不匹配');
    }
    final nameEnd = off + 30 + _readU16LE(bytes, off + 26);
    final dataOffset = nameEnd + _readU16LE(bytes, off + 28);
    if (nameEnd > bytes.length ||
        dataOffset > bytes.length ||
        e.compressedSize < 0 ||
        e.compressedSize > bytes.length - dataOffset) {
      throw const FormatException('ZIP 文件名或长度不匹配');
    }
    end = dataOffset + e.compressedSize;
    if (utf8.decode(Uint8List.sublistView(bytes, off + 30, nameEnd)) != record.rawName) {
      throw const FormatException('ZIP 文件名或长度不匹配');
    }
    final compressed = Uint8List.sublistView(bytes, dataOffset, end);
    final data = record.method == 0 ? compressed : inflateRawBytes(compressed, maxBytes: e.size);
    if (data == null || data.length != e.size || crc32(data) != record.crc) {
      throw FormatException('解包或校验失败：${e.path}');
    }
    if (!e.isDir) output[e.path] = data;
  }
  return output;
}

List<ArchiveEntry> _sortArchiveEntries(List<ArchiveEntry> list) {
  final sorted = List<ArchiveEntry>.from(list);
  sorted.sort((a, b) {
    if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
    return a.path.toLowerCase().compareTo(b.path.toLowerCase());
  });
  return sorted;
}

ArchiveListing _parseTarBytesListing(
  Uint8List tarBytes, {
  required String format,
  required int archiveBytes,
  int maxEntries = 2500,
}) {
  final entries = <ArchiveEntry>[];
  var totalEntries = 0;
  var totalSize = 0;
  var truncated = false;
  var off = 0;
  String? pendingLongName;
  Map<String, String>? pendingPax;

  while (off + 512 <= tarBytes.length) {
    if (_isZeroTarBlock(tarBytes, off)) break;
    final rawName = _readTarString(tarBytes, off, 100);
    final size = _parseTarOctal(tarBytes, off + 124, 12);
    final mtime = _parseTarOctal(tarBytes, off + 136, 12);
    final typeFlag = tarBytes[off + 156];
    final prefix = _readTarString(tarBytes, off + 345, 155);
    off += 512;

    if (size < 0 || size > tarBytes.length - off) break;
    final headerPadded = _tarPaddedSize(size);
    if (headerPadded < 0) break;

    if (typeFlag == 0x4C /* L: GNU LongName */) {
      pendingLongName = _readTarString(tarBytes, off, size);
      if (headerPadded > tarBytes.length - off) break;
      off += headerPadded;
      continue;
    }
    if (typeFlag == 0x78 /* x: PAX */) {
      pendingPax = _parsePaxRecords(Uint8List.sublistView(tarBytes, off, off + size));
      if (headerPadded > tarBytes.length - off) break;
      off += headerPadded;
      continue;
    }
    if (typeFlag == 0x67 /* g: PAX global */) {
      if (headerPadded > tarBytes.length - off) break;
      off += headerPadded;
      continue;
    }

    var effSize = size;
    final paxSizeRaw = pendingPax?['size'];
    if (paxSizeRaw != null) {
      final parsedPaxSize = _parseNonNegativeDecimal(paxSizeRaw);
      if (parsedPaxSize < 0) break;
      effSize = parsedPaxSize;
    }
    if (effSize < 0 || effSize > tarBytes.length - off) break;
    final effPadded = _tarPaddedSize(effSize);
    if (effPadded < 0) break;

    final combined = pendingPax?['path'] ??
        pendingLongName ??
        (prefix.isNotEmpty ? '$prefix/$rawName' : rawName);
    pendingLongName = null;
    pendingPax = null;

    final isDir = typeFlag == 0x35 /* '5' */ || combined.endsWith('/');
    final isRegular = typeFlag == 0 || typeFlag == 0x30 /* '0' */ || typeFlag == 0x37;
    final norm = _normalizeArchiveEntryPath(combined);
    if (norm.isNotEmpty && (isDir || isRegular)) {
      totalEntries++;
      if (!isDir && effSize > 0 && totalSize <= _kMaxSafeArchiveInt - effSize) {
        totalSize += effSize;
      }
      if (entries.length < maxEntries) {
        final parts = norm.split('/');
        entries.add(
          ArchiveEntry(
            path: norm,
            name: parts.last,
            isDir: isDir,
            size: isDir ? 0 : effSize,
            compressedSize: isDir ? 0 : effSize,
            modifiedAtMs: mtime > 0 && mtime <= _kMaxTarMtimeSeconds ? mtime * 1000 : null,
          ),
        );
      } else {
        truncated = true;
      }
    }
    if (effPadded > tarBytes.length - off) break;
    off += effPadded;
  }

  return ArchiveListing(
    format: format,
    archiveBytes: archiveBytes,
    totalEntries: totalEntries,
    truncated: truncated,
    totalSize: totalSize,
    totalCompressedSize: archiveBytes,
    entries: _sortArchiveEntries(entries),
  );
}

Uint8List? _extractTarEntryFromBytes(Uint8List tarBytes, String targetPath, int maxBytes) {
  final normTarget = _normalizeArchiveEntryPath(targetPath);
  if (normTarget.isEmpty) return null;
  var off = 0;
  String? pendingLongName;
  Map<String, String>? pendingPax;

  while (off + 512 <= tarBytes.length) {
    if (_isZeroTarBlock(tarBytes, off)) break;
    final rawName = _readTarString(tarBytes, off, 100);
    final size = _parseTarOctal(tarBytes, off + 124, 12);
    final typeFlag = tarBytes[off + 156];
    final prefix = _readTarString(tarBytes, off + 345, 155);
    off += 512;

    if (size < 0 || size > tarBytes.length - off) break;
    final headerPadded = _tarPaddedSize(size);
    if (headerPadded < 0) break;

    if (typeFlag == 0x4C) {
      pendingLongName = _readTarString(tarBytes, off, size);
      if (headerPadded > tarBytes.length - off) break;
      off += headerPadded;
      continue;
    }
    if (typeFlag == 0x78) {
      pendingPax = _parsePaxRecords(Uint8List.sublistView(tarBytes, off, off + size));
      if (headerPadded > tarBytes.length - off) break;
      off += headerPadded;
      continue;
    }
    if (typeFlag == 0x67) {
      if (headerPadded > tarBytes.length - off) break;
      off += headerPadded;
      continue;
    }

    var effSize = size;
    final paxSizeRaw = pendingPax?['size'];
    if (paxSizeRaw != null) {
      final parsedPaxSize = _parseNonNegativeDecimal(paxSizeRaw);
      if (parsedPaxSize < 0) break;
      effSize = parsedPaxSize;
    }
    if (effSize < 0 || effSize > tarBytes.length - off) break;
    final effPadded = _tarPaddedSize(effSize);
    if (effPadded < 0) break;

    final combined = pendingPax?['path'] ??
        pendingLongName ??
        (prefix.isNotEmpty ? '$prefix/$rawName' : rawName);
    pendingLongName = null;
    pendingPax = null;

    final isRegular = typeFlag == 0 || typeFlag == 0x30 || typeFlag == 0x37;
    final norm = _normalizeArchiveEntryPath(combined);
    if (isRegular && norm == normTarget) {
      if (effSize < 0 || effSize > maxBytes || effSize > tarBytes.length - off) return null;
      return Uint8List.fromList(Uint8List.sublistView(tarBytes, off, off + effSize));
    }
    if (effPadded > tarBytes.length - off) break;
    off += effPadded;
  }
  return null;
}

String _readGzipInnerFilename(Uint8List gzBytes, String? outerFilename) {
  if (gzBytes.length >= 10 && gzBytes[0] == 0x1F && gzBytes[1] == 0x8B) {
    final flg = gzBytes[3];
    var pos = 10;
    if ((flg & 0x04) != 0 && pos + 2 <= gzBytes.length) {
      final xlen = _readU16LE(gzBytes, pos);
      pos += 2 + xlen;
    }
    if ((flg & 0x08) != 0 && pos < gzBytes.length) {
      var end = pos;
      while (end < gzBytes.length && gzBytes[end] != 0) {
        end++;
      }
      if (end > pos) {
        final decoded = utf8
            .decode(Uint8List.sublistView(gzBytes, pos, end), allowMalformed: true)
            .trim();
        final norm = _normalizeArchiveEntryPath(decoded);
        if (norm.isNotEmpty) return norm;
      }
    }
  }
  final base = (outerFilename ?? 'archive.gz').split(RegExp(r'[/\\]')).last;
  if (base.toLowerCase().endsWith('.gz') && base.length > 3) {
    return base.substring(0, base.length - 3);
  }
  return '$base.out';
}

/// Pure-Dart archive listing parser for in-memory bytes (ZIP, TAR, TAR.GZ, GZIP).
ArchiveListing parseArchiveBytes(
  Uint8List bytes, {
  String? filename,
  int maxEntries = 2500,
}) {
  if (_isZipMagic(bytes)) {
    final records = _parseZipCentralDirectory(bytes);
    if (records == null) {
      return ArchiveListing(
        format: 'zip',
        archiveBytes: bytes.length,
        totalEntries: 0,
        truncated: false,
        totalSize: 0,
        totalCompressedSize: bytes.length,
        entries: const [],
        unsupportedReason: 'ZIP 目录结构损坏或不完整',
      );
    }
    var totalSize = 0;
    var totalComp = 0;
    for (final r in records) {
      if (!r.entry.isDir) {
        if (r.entry.size > 0 && totalSize <= _kMaxSafeArchiveInt - r.entry.size) {
          totalSize += r.entry.size;
        }
        if (r.entry.compressedSize > 0 &&
            totalComp <= _kMaxSafeArchiveInt - r.entry.compressedSize) {
          totalComp += r.entry.compressedSize;
        }
      }
    }
    final sorted = _sortArchiveEntries(records.map((r) => r.entry).toList());
    final truncated = sorted.length > maxEntries;
    return ArchiveListing(
      format: 'zip',
      archiveBytes: bytes.length,
      totalEntries: sorted.length,
      truncated: truncated,
      totalSize: totalSize,
      totalCompressedSize: totalComp,
      entries: truncated ? sorted.sublist(0, maxEntries) : sorted,
    );
  }

  if (_isGzipMagic(bytes)) {
    final inflated = gunzipBytes(bytes, maxBytes: 32 * 1024 * 1024);
    if (inflated != null && _looksLikeTarHeader(inflated)) {
      return _parseTarBytesListing(
        inflated,
        format: 'tar.gz',
        archiveBytes: bytes.length,
        maxEntries: maxEntries,
      );
    }
    final innerName = _readGzipInnerFilename(bytes, filename);
    final innerSize = inflated?.length ??
        (bytes.length >= 4 ? _readU32LE(bytes, bytes.length - 4) : bytes.length);
    return ArchiveListing(
      format: 'gzip',
      archiveBytes: bytes.length,
      totalEntries: 1,
      truncated: false,
      totalSize: innerSize,
      totalCompressedSize: bytes.length,
      entries: [
        ArchiveEntry(
          path: innerName,
          name: innerName.split('/').last,
          isDir: false,
          size: innerSize,
          compressedSize: bytes.length,
        ),
      ],
    );
  }

  if (_looksLikeTarHeader(bytes)) {
    return _parseTarBytesListing(
      bytes,
      format: 'tar',
      archiveBytes: bytes.length,
      maxEntries: maxEntries,
    );
  }

  if (_is7zMagic(bytes) || (filename ?? '').toLowerCase().endsWith('.7z')) {
    return ArchiveListing(
      format: '7z',
      archiveBytes: bytes.length,
      totalEntries: 0,
      truncated: false,
      totalSize: 0,
      totalCompressedSize: bytes.length,
      entries: const [],
      unsupportedReason: '7-Zip (.7z) 格式暂不支持应用内在线解压，可导出或查看 Hex 字节信息',
    );
  }

  if (_isRarMagic(bytes) || (filename ?? '').toLowerCase().endsWith('.rar')) {
    return ArchiveListing(
      format: 'rar',
      archiveBytes: bytes.length,
      totalEntries: 0,
      truncated: false,
      totalSize: 0,
      totalCompressedSize: bytes.length,
      entries: const [],
      unsupportedReason: 'RAR 格式暂不支持应用内在线解压，可导出使用系统解压工具打开',
    );
  }

  return ArchiveListing(
    format: 'unsupported',
    archiveBytes: bytes.length,
    totalEntries: 0,
    truncated: false,
    totalSize: 0,
    totalCompressedSize: bytes.length,
    entries: const [],
    unsupportedReason: '暂不支持解析该压缩包格式，可点击下方「分享 / 导出」打开',
  );
}

Uint8List? _extractZipRecordBytes(
  Uint8List archiveBytes,
  _ZipInternalRecord match, {
  int maxBytes = 8 * 1024 * 1024,
}) {
  if (match.entry.encrypted) return null;
  if (match.entry.size < 0 || match.entry.size > maxBytes) return null;
  final off = match.localHeaderOffset;
  if (off < 0 || off > archiveBytes.length - 30) return null;
  if (archiveBytes[off] != 0x50 ||
      archiveBytes[off + 1] != 0x4B ||
      archiveBytes[off + 2] != 0x03 ||
      archiveBytes[off + 3] != 0x04) {
    return null;
  }
  final localNameLen = _readU16LE(archiveBytes, off + 26);
  final localExtraLen = _readU16LE(archiveBytes, off + 28);
  final headerLen = 30 + localNameLen + localExtraLen;
  if (headerLen > archiveBytes.length - off) return null;
  final dataOff = off + headerLen;
  final compSize = match.entry.compressedSize;
  if (compSize < 0 ||
      dataOff < 0 ||
      dataOff > archiveBytes.length ||
      compSize > archiveBytes.length - dataOff) {
    return null;
  }
  final compSlice = Uint8List.sublistView(archiveBytes, dataOff, dataOff + compSize);
  if (match.method == 0) {
    return Uint8List.fromList(compSlice);
  }
  if (match.method == 8) {
    return inflateRawBytes(compSlice, maxBytes: maxBytes);
  }
  return null;
}

/// Pure-Dart single-entry extractor for in-memory ZIP / TAR / TAR.GZ / GZIP archives.
Uint8List? extractArchiveEntryBytes(
  Uint8List archiveBytes,
  String entryPath, {
  String? filename,
  int maxBytes = 8 * 1024 * 1024,
}) {
  final normTarget = _normalizeArchiveEntryPath(entryPath);
  if (normTarget.isEmpty) return null;

  if (_isZipMagic(archiveBytes)) {
    final records = _parseZipCentralDirectory(archiveBytes);
    if (records == null) return null;
    _ZipInternalRecord? match;
    for (final r in records) {
      if (!r.entry.isDir && r.entry.path == normTarget) {
        match = r;
        break;
      }
    }
    if (match == null) return null;
    return _extractZipRecordBytes(archiveBytes, match, maxBytes: maxBytes);
  }

  if (_isGzipMagic(archiveBytes)) {
    final inflated = gunzipBytes(archiveBytes, maxBytes: math.max(maxBytes, 32 * 1024 * 1024));
    if (inflated == null) return null;
    if (_looksLikeTarHeader(inflated)) {
      return _extractTarEntryFromBytes(inflated, normTarget, maxBytes);
    }
    if (inflated.length > maxBytes) return null;
    return inflated;
  }

  if (_looksLikeTarHeader(archiveBytes)) {
    return _extractTarEntryFromBytes(archiveBytes, normTarget, maxBytes);
  }
  return null;
}

// ═══════════════════════════════════════════════════════════════════════════
// Smart Text Decoding (UTF-8 BOM / UTF-16 LE / UTF-16 BE)
// ═══════════════════════════════════════════════════════════════════════════

/// Decodes raw file bytes into text, transparently handling UTF-8 BOM,
/// Windows UTF-16 LE / BE (with or without BOM), and Latin-1 fallback without
/// corrupting characters with replacement diamonds.
String decodeTextBytesSmart(Uint8List bytes) {
  if (bytes.isEmpty) return '';
  if (bytes.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
    return utf8.decode(Uint8List.sublistView(bytes, 3), allowMalformed: true);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
    final codeUnits = <int>[];
    for (var i = 2; i + 1 < bytes.length; i += 2) {
      codeUnits.add(bytes[i] | (bytes[i + 1] << 8));
    }
    return String.fromCharCodes(codeUnits);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
    final codeUnits = <int>[];
    for (var i = 2; i + 1 < bytes.length; i += 2) {
      codeUnits.add((bytes[i] << 8) | bytes[i + 1]);
    }
    return String.fromCharCodes(codeUnits);
  }
  // Heuristic detection for BOM-less UTF-16LE / UTF-16BE ASCII-heavy text files.
  final samplePairs = math.min(bytes.length ~/ 2, 256);
  if (samplePairs >= 4 && bytes.length.isEven) {
    var evenZeros = 0;
    var oddZeros = 0;
    for (var i = 0; i < samplePairs; i++) {
      if (bytes[i * 2] == 0) evenZeros++;
      if (bytes[i * 2 + 1] == 0) oddZeros++;
    }
    if (oddZeros >= (samplePairs * 0.6) && evenZeros <= (samplePairs * 0.1)) {
      final codeUnits = <int>[];
      for (var i = 0; i + 1 < bytes.length; i += 2) {
        codeUnits.add(bytes[i] | (bytes[i + 1] << 8));
      }
      return String.fromCharCodes(codeUnits);
    }
    if (evenZeros >= (samplePairs * 0.6) && oddZeros <= (samplePairs * 0.1)) {
      final codeUnits = <int>[];
      for (var i = 0; i + 1 < bytes.length; i += 2) {
        codeUnits.add((bytes[i] << 8) | bytes[i + 1]);
      }
      return String.fromCharCodes(codeUnits);
    }
  }
  try {
    return utf8.decode(bytes);
  } on FormatException {
    final decoded = utf8.decode(bytes, allowMalformed: true);
    var replacementCount = 0;
    for (final cu in decoded.codeUnits) {
      if (cu == 0xFFFD) replacementCount++;
    }
    // High density of invalid UTF-8 sequences without NUL bytes -> clean Latin-1 fallback.
    if (decoded.isNotEmpty && (replacementCount / decoded.length) > 0.08) {
      return latin1.decode(bytes);
    }
    return decoded;
  }
}

/// Returns true when bytes appear to be binary (ignoring valid UTF-16 LE/BE text files).
bool looksLikeBinaryBytesSmart(Uint8List bytes) {
  if (bytes.isEmpty) return false;
  if (bytes.length >= 2 &&
      ((bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF))) {
    return false;
  }
  final samplePairs = math.min(bytes.length ~/ 2, 256);
  if (samplePairs >= 4 && bytes.length.isEven) {
    var evenZeros = 0;
    var oddZeros = 0;
    for (var i = 0; i < samplePairs; i++) {
      if (bytes[i * 2] == 0) evenZeros++;
      if (bytes[i * 2 + 1] == 0) oddZeros++;
    }
    if ((oddZeros >= (samplePairs * 0.6) && evenZeros <= (samplePairs * 0.1)) ||
        (evenZeros >= (samplePairs * 0.6) && oddZeros <= (samplePairs * 0.1))) {
      return false;
    }
  }
  final sampleLen = math.min(bytes.length, 4096);
  var bad = 0;
  for (var i = 0; i < sampleLen; i++) {
    final b = bytes[i];
    if (b == 0) return true;
    if (b < 7 || (b > 14 && b < 32 && b != 27)) bad++;
  }
  return sampleLen > 0 && (bad / sampleLen) > 0.25;
}

// ═══════════════════════════════════════════════════════════════════════════
// Pure-Dart Native Office Preview Extractors (DOCX / XLSX / PPTX / RTF)
// ═══════════════════════════════════════════════════════════════════════════

String _unescapeXmlEntities(String input) {
  if (!input.contains('&')) return input;
  return input
      .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
        final code = int.tryParse(m.group(1)!, radix: 16);
        return code != null && code > 0 && code <= 0x10FFFF ? String.fromCharCode(code) : '';
      })
      .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
        final code = int.tryParse(m.group(1)!);
        return code != null && code > 0 && code <= 0x10FFFF ? String.fromCharCode(code) : '';
      })
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&');
}

String _extractDocxParagraphText(String pXml) {
  final out = StringBuffer();
  final runRe = RegExp(r'<w:r\b[^>]*>([\s\S]*?)</w:r>');
  var matchedRuns = false;
  for (final r in runRe.allMatches(pXml)) {
    matchedRuns = true;
    final runBody = r.group(1) ?? '';
    final isBold = RegExp(r'<w:b\b(?![^>]*(?:val="0"|val="false"))').hasMatch(runBody);
    final runBuf = StringBuffer();
    final tokenRe = RegExp(r'<w:t\b[^>]*>([\s\S]*?)</w:t>|<w:tab\b[^>]*/?>|<w:br\b[^>]*/?>');
    for (final tok in tokenRe.allMatches(runBody)) {
      final raw = tok.group(0) ?? '';
      if (raw.startsWith('<w:tab')) {
        runBuf.write('    ');
      } else if (raw.startsWith('<w:br')) {
        runBuf.write('\n');
      } else {
        runBuf.write(_unescapeXmlEntities(tok.group(1) ?? ''));
      }
    }
    final seg = runBuf.toString();
    if (seg.isEmpty) continue;
    if (isBold && seg.trim().isNotEmpty && !seg.contains('\n')) {
      out.write('**$seg**');
    } else {
      out.write(seg);
    }
  }
  if (!matchedRuns) {
    final tRe = RegExp(r'<w:t\b[^>]*>([\s\S]*?)</w:t>');
    for (final m in tRe.allMatches(pXml)) {
      out.write(_unescapeXmlEntities(m.group(1) ?? ''));
    }
  }
  return out.toString().trim();
}

/// Extracts readable Markdown (headings, lists, paragraphs, and tables) from a `.docx` file.
String? extractDocxMarkdown(Uint8List docxBytes) {
  final docBytes = extractArchiveEntryBytes(docxBytes, 'word/document.xml', maxBytes: 8 * 1024 * 1024);
  if (docBytes == null || docBytes.isEmpty) return null;
  final xml = utf8.decode(docBytes, allowMalformed: true);
  final bodyMatch = RegExp(r'<w:body\b[^>]*>([\s\S]*?)</w:body>').firstMatch(xml);
  final body = bodyMatch?.group(1) ?? xml;

  final blocks = <String>[];
  // Match top-level tables and paragraphs in document order.
  final topRe = RegExp(r'<w:tbl\b[^>]*>[\s\S]*?</w:tbl>|<w:p\b[^>]*>[\s\S]*?</w:p>');
  for (final m in topRe.allMatches(body)) {
    final chunk = m.group(0) ?? '';
    if (chunk.startsWith('<w:tbl')) {
      final tableRows = <List<String>>[];
      for (final tr in RegExp(r'<w:tr\b[^>]*>([\s\S]*?)</w:tr>').allMatches(chunk)) {
        final cells = <String>[];
        for (final tc in RegExp(r'<w:tc\b[^>]*>([\s\S]*?)</w:tc>').allMatches(tr.group(1) ?? '')) {
          final cellParts = <String>[];
          for (final cp in RegExp(r'<w:p\b[^>]*>[\s\S]*?</w:p>').allMatches(tc.group(1) ?? '')) {
            final pt = _extractDocxParagraphText(cp.group(0) ?? '').replaceAll('|', r'\|');
            if (pt.isNotEmpty) cellParts.add(pt);
          }
          cells.add(cellParts.join(' '));
        }
        if (cells.isNotEmpty) tableRows.add(cells);
      }
      if (tableRows.isNotEmpty) {
        final colCount = tableRows.fold<int>(0, (mx, r) => math.max(mx, r.length));
        if (colCount > 0) {
          final md = StringBuffer();
          final header = List<String>.generate(
            colCount,
            (i) => i < tableRows[0].length ? tableRows[0][i] : '',
          );
          md.writeln('| ${header.join(' | ')} |');
          md.writeln('| ${List.filled(colCount, '---').join(' | ')} |');
          for (var r = 1; r < tableRows.length; r++) {
            final row = List<String>.generate(
              colCount,
              (i) => i < tableRows[r].length ? tableRows[r][i] : '',
            );
            md.writeln('| ${row.join(' | ')} |');
          }
          blocks.add(md.toString().trimRight());
        }
      }
      continue;
    }

    final text = _extractDocxParagraphText(chunk);
    if (text.isEmpty) continue;
    final styleMatch = RegExp(r'<w:pStyle\b[^>]*w:val="([^"]+)"').firstMatch(chunk);
    final style = (styleMatch?.group(1) ?? '').toLowerCase();
    final isList = chunk.contains('<w:numPr');
    if (style == 'title' || style == 'heading1' || style == '1') {
      blocks.add('# ${text.replaceAll('**', '')}');
    } else if (style == 'subtitle' || style == 'heading2' || style == '2') {
      blocks.add('## ${text.replaceAll('**', '')}');
    } else if (style == 'heading3' || style == '3') {
      blocks.add('### ${text.replaceAll('**', '')}');
    } else if (style.startsWith('heading') && style.length > 7) {
      blocks.add('#### ${text.replaceAll('**', '')}');
    } else if (isList) {
      blocks.add('- $text');
    } else {
      blocks.add(text);
    }
  }

  if (blocks.isEmpty) return null;
  return blocks.join('\n\n');
}

class XlsxSheetData {
  const XlsxSheetData({
    required this.name,
    required this.rows,
    this.truncated = false,
  });

  final String name;
  final List<List<String>> rows;
  final bool truncated;
}

int _excelColRefToIndex(String ref) {
  var col = 0;
  for (var i = 0; i < ref.length; i++) {
    final c = ref.codeUnitAt(i);
    if (c >= 65 && c <= 90) {
      col = col * 26 + (c - 64);
    } else if (c >= 97 && c <= 122) {
      col = col * 26 + (c - 96);
    } else {
      break;
    }
  }
  return math.max(0, col - 1);
}

final RegExp _xlsxSiRe = RegExp(r'<si\b[^>]*>([\s\S]*?)</si>');
final RegExp _xlsxTRe = RegExp(r'<t\b[^>]*>([\s\S]*?)</t>');
final RegExp _xlsxRelRe = RegExp(r'<Relationship\b([^>]+)/?>');
final RegExp _xlsxIdAttrRe = RegExp(r'Id="([^"]+)"');
final RegExp _xlsxTargetAttrRe = RegExp(r'Target="([^"]+)"');
final RegExp _xlsxLeadingSlashRe = RegExp(r'^/+');
final RegExp _xlsxSheetRe = RegExp(r'<sheet\b([^>]+)/?>');
final RegExp _xlsxNameAttrRe = RegExp(r'name="([^"]+)"');
final RegExp _xlsxRIdAttrRe = RegExp(r'(?:r:)?id="([^"]+)"');
final RegExp _xlsxFallbackSheetPathRe =
    RegExp(r'^xl/worksheets/sheet\d+\.xml$', caseSensitive: false);
final RegExp _xlsxRowRe = RegExp(r'<row\b[^>]*>([\s\S]*?)</row>');
final RegExp _xlsxCellRe = RegExp(r'<c\b([^>]*)>([\s\S]*?)</c>');
final RegExp _xlsxCellRefRe = RegExp(r'r="([A-Za-z]+\d+)"');
final RegExp _xlsxCellTypeRe = RegExp(r't="([^"]+)"');
final RegExp _xlsxValRe = RegExp(r'<v\b[^>]*>([\s\S]*?)</v>');

/// Extracts multi-sheet tables from an `.xlsx` workbook purely in Dart.
List<XlsxSheetData> extractXlsxSheets(
  Uint8List xlsxBytes, {
  int maxRows = 250,
  int maxCols = 36,
  int maxSheets = _kMaxXlsxSheets,
}) {
  if (!_isZipMagic(xlsxBytes) || maxSheets <= 0) return const [];
  final records = _parseZipCentralDirectory(xlsxBytes);
  if (records == null || records.isEmpty) return const [];

  final recordByPath = <String, _ZipInternalRecord>{};
  for (final r in records) {
    if (!r.entry.isDir) {
      recordByPath.putIfAbsent(r.entry.path, () => r);
    }
  }
  Uint8List? readZipEntry(String entryPath, {int maxBytes = 8 * 1024 * 1024}) {
    final norm = _normalizeArchiveEntryPath(entryPath);
    if (norm.isEmpty) return null;
    final rec = recordByPath[norm];
    if (rec == null) return null;
    return _extractZipRecordBytes(xlsxBytes, rec, maxBytes: maxBytes);
  }

  // 1. Parse sharedStrings.xml if present.
  final sharedStrings = <String>[];
  final ssBytes = readZipEntry('xl/sharedStrings.xml', maxBytes: 8 * 1024 * 1024);
  if (ssBytes != null && ssBytes.isNotEmpty) {
    final ssXml = utf8.decode(ssBytes, allowMalformed: true);
    for (final si in _xlsxSiRe.allMatches(ssXml)) {
      final sb = StringBuffer();
      for (final t in _xlsxTRe.allMatches(si.group(1) ?? '')) {
        sb.write(_unescapeXmlEntities(t.group(1) ?? ''));
      }
      sharedStrings.add(sb.toString());
    }
  }

  // 2. Map sheet names to worksheet XML paths via workbook.xml + workbook.xml.rels.
  final relIdToTarget = <String, String>{};
  final relsBytes = readZipEntry('xl/_rels/workbook.xml.rels');
  if (relsBytes != null) {
    final relsXml = utf8.decode(relsBytes, allowMalformed: true);
    for (final rel in _xlsxRelRe.allMatches(relsXml)) {
      final attrs = rel.group(1) ?? '';
      final id = _xlsxIdAttrRe.firstMatch(attrs)?.group(1);
      final target = _xlsxTargetAttrRe.firstMatch(attrs)?.group(1);
      if (id != null && target != null) {
        final clean = target.replaceFirst(_xlsxLeadingSlashRe, '');
        relIdToTarget[id] = clean.startsWith('xl/') ? clean : 'xl/$clean';
      }
    }
  }

  final sheetSpecs = <({String name, String path})>[];
  final wbBytes = readZipEntry('xl/workbook.xml');
  if (wbBytes != null) {
    final wbXml = utf8.decode(wbBytes, allowMalformed: true);
    var idx = 0;
    for (final sh in _xlsxSheetRe.allMatches(wbXml)) {
      idx++;
      final attrs = sh.group(1) ?? '';
      final name = _unescapeXmlEntities(
        _xlsxNameAttrRe.firstMatch(attrs)?.group(1) ?? 'Sheet$idx',
      );
      final rId = _xlsxRIdAttrRe.firstMatch(attrs)?.group(1);
      final target = (rId != null ? relIdToTarget[rId] : null) ?? 'xl/worksheets/sheet$idx.xml';
      sheetSpecs.add((name: name, path: target));
    }
  }

  if (sheetSpecs.isEmpty) {
    final fallback = _sortArchiveEntries(records.map((r) => r.entry).toList())
        .where((e) => !e.isDir && _xlsxFallbackSheetPathRe.hasMatch(e.path))
        .toList();
    for (var i = 0; i < fallback.length; i++) {
      sheetSpecs.add((name: 'Sheet${i + 1}', path: fallback[i].path));
    }
  }

  final sheets = <XlsxSheetData>[];
  final sheetCap = math.min(sheetSpecs.length, maxSheets);
  for (var i = 0; i < sheetCap; i++) {
    final spec = sheetSpecs[i];
    final wsBytes = readZipEntry(spec.path, maxBytes: 8 * 1024 * 1024);
    if (wsBytes == null || wsBytes.isEmpty) continue;
    final wsXml = utf8.decode(wsBytes, allowMalformed: true);
    final rows = <List<String>>[];
    var truncated = false;
    for (final rowMatch in _xlsxRowRe.allMatches(wsXml)) {
      if (rows.length >= maxRows) {
        truncated = true;
        break;
      }
      final rowBody = rowMatch.group(1) ?? '';
      final cells = <String>[];
      for (final cMatch in _xlsxCellRe.allMatches(rowBody)) {
        final attrs = cMatch.group(1) ?? '';
        final body = cMatch.group(2) ?? '';
        final ref = _xlsxCellRefRe.firstMatch(attrs)?.group(1);
        final colIdx = ref != null ? _excelColRefToIndex(ref) : cells.length;
        if (colIdx >= maxCols) continue;
        while (cells.length <= colIdx) {
          cells.add('');
        }
        final type = _xlsxCellTypeRe.firstMatch(attrs)?.group(1) ?? '';
        String val = '';
        if (type == 'inlineStr') {
          final sb = StringBuffer();
          for (final t in _xlsxTRe.allMatches(body)) {
            sb.write(_unescapeXmlEntities(t.group(1) ?? ''));
          }
          val = sb.toString();
        } else {
          final rawV = _xlsxValRe.firstMatch(body)?.group(1) ?? '';
          if (type == 's') {
            final idx = int.tryParse(rawV.trim());
            val = (idx != null && idx >= 0 && idx < sharedStrings.length) ? sharedStrings[idx] : rawV;
          } else if (type == 'b') {
            val = rawV.trim() == '1' ? 'TRUE' : 'FALSE';
          } else {
            val = _unescapeXmlEntities(rawV);
          }
        }
        cells[colIdx] = val;
      }
      if (cells.any((c) => c.trim().isNotEmpty)) {
        rows.add(cells);
      }
    }
    sheets.add(XlsxSheetData(name: spec.name, rows: rows, truncated: truncated));
  }
  return sheets;
}

class PptxSlideData {
  const PptxSlideData({
    required this.index,
    required this.title,
    required this.lines,
  });

  final int index;
  final String title;
  final List<String> lines;
}

final RegExp _pptxSlidePathRe = RegExp(r'^ppt/slides/slide(\d+)\.xml$', caseSensitive: false);
final RegExp _pptxShapeRe = RegExp(r'<p:sp\b[^>]*>([\s\S]*?)</p:sp>');
final RegExp _pptxTitlePhRe = RegExp(r'<p:ph\b[^>]*type="(?:title|ctrTitle)"');
final RegExp _pptxParaRe = RegExp(r'<a:p\b[^>]*>([\s\S]*?)</a:p>');
final RegExp _pptxTextRe = RegExp(r'<a:t\b[^>]*>([\s\S]*?)</a:t>');

/// Extracts numbered slides with titles & bullet lines from a `.pptx` deck.
List<PptxSlideData> extractPptxSlides(
  Uint8List pptxBytes, {
  int maxSlides = _kMaxPptxSlides,
}) {
  if (!_isZipMagic(pptxBytes) || maxSlides <= 0) return const [];
  final records = _parseZipCentralDirectory(pptxBytes);
  if (records == null || records.isEmpty) return const [];

  final seenPaths = <String>{};
  final slideEntries = <({int num, _ZipInternalRecord record})>[];
  for (final r in records) {
    final e = r.entry;
    if (e.isDir) continue;
    final m = _pptxSlidePathRe.firstMatch(e.path);
    if (m != null && seenPaths.add(e.path)) {
      slideEntries.add((num: int.tryParse(m.group(1)!) ?? 0, record: r));
    }
  }
  slideEntries.sort((a, b) => a.num.compareTo(b.num));

  final slides = <PptxSlideData>[];
  final slideCap = math.min(slideEntries.length, maxSlides);
  for (var i = 0; i < slideCap; i++) {
    final s = slideEntries[i];
    final bytes = _extractZipRecordBytes(pptxBytes, s.record, maxBytes: 4 * 1024 * 1024);
    if (bytes == null || bytes.isEmpty) continue;
    final xml = utf8.decode(bytes, allowMalformed: true);
    String title = '';
    final lines = <String>[];

    for (final sp in _pptxShapeRe.allMatches(xml)) {
      final spBody = sp.group(1) ?? '';
      final isTitleShape = _pptxTitlePhRe.hasMatch(spBody);
      final shapeParas = <String>[];
      for (final p in _pptxParaRe.allMatches(spBody)) {
        final pb = StringBuffer();
        for (final t in _pptxTextRe.allMatches(p.group(1) ?? '')) {
          pb.write(_unescapeXmlEntities(t.group(1) ?? ''));
        }
        final text = pb.toString().trim();
        if (text.isNotEmpty) shapeParas.add(text);
      }
      if (shapeParas.isEmpty) continue;
      if (isTitleShape && title.isEmpty) {
        title = shapeParas.join(' ');
      } else {
        lines.addAll(shapeParas);
      }
    }

    if (title.isEmpty && lines.isNotEmpty) {
      title = lines.removeAt(0);
    }
    slides.add(
      PptxSlideData(
        index: s.num,
        title: title.isEmpty ? '幻灯片 ${s.num}' : title,
        lines: lines,
      ),
    );
  }
  return slides;
}

bool _isAsciiLetter(int cu) => (cu >= 0x41 && cu <= 0x5A) || (cu >= 0x61 && cu <= 0x7A);
bool _isAsciiDigit(int cu) => cu >= 0x30 && cu <= 0x39;

/// Converts basic RTF markup into clean readable plain text.
String extractRtfPlainText(String rtf) {
  if (!rtf.trimLeft().startsWith(r'{\rtf')) return rtf;
  const skipDestinations = {
    'fonttbl',
    'colortbl',
    'stylesheet',
    'info',
    'pict',
    'object',
    'header',
    'footer',
    'listtable',
    'listoverridetable',
    'revtbl',
    'rsidtbl',
  };

  final out = StringBuffer();
  final stack = <({int uc, bool skip})>[];
  var uc = 1;
  var skip = false;
  var i = 0;
  final n = rtf.length;

  while (i < n) {
    final ch = rtf[i];
    if (ch == '{') {
      stack.add((uc: uc, skip: skip));
      i++;
      continue;
    }
    if (ch == '}') {
      if (stack.isNotEmpty) {
        final prev = stack.removeLast();
        uc = prev.uc;
        skip = prev.skip;
      }
      i++;
      continue;
    }
    if (ch == '\r' || ch == '\n') {
      i++;
      continue;
    }
    if (ch == r'\') {
      i++;
      if (i >= n) break;
      final next = rtf[i];
      if (next == r'\' || next == '{' || next == '}') {
        if (!skip) out.write(next);
        i++;
        continue;
      }
      if (next == '*') {
        skip = true;
        i++;
        continue;
      }
      if (next == '~') {
        if (!skip) out.write(' ');
        i++;
        continue;
      }
      if (next == "'" && i + 2 < n) {
        final hex = rtf.substring(i + 1, i + 3);
        final code = int.tryParse(hex, radix: 16);
        if (!skip && code != null) out.writeCharCode(code);
        i += 3;
        continue;
      }
      // Control word `[a-zA-Z]+(-?\d+)? ?`
      final start = i;
      while (i < n && _isAsciiLetter(rtf.codeUnitAt(i))) {
        i++;
      }
      final word = rtf.substring(start, i);
      var numStr = '';
      if (i < n && (rtf.codeUnitAt(i) == 0x2D /* - */ || _isAsciiDigit(rtf.codeUnitAt(i)))) {
        final ns = i;
        i++;
        while (i < n && _isAsciiDigit(rtf.codeUnitAt(i))) {
          i++;
        }
        numStr = rtf.substring(ns, i);
      }
      if (i < n && rtf.codeUnitAt(i) == 0x20) i++;

      if (skipDestinations.contains(word)) {
        skip = true;
      } else if (word == 'uc') {
        uc = (int.tryParse(numStr) ?? 1).clamp(0, 32);
      } else if (word == 'u' && numStr.isNotEmpty) {
        var code = int.tryParse(numStr) ?? 0;
        if (code < 0) code += 65536;
        if (!skip && code > 0 && code <= 0x10FFFF) {
          out.writeCharCode(code);
        }
        // Skip uc replacement chars
        var skipped = 0;
        while (skipped < uc && i < n && rtf[i] != '{' && rtf[i] != '}') {
          if (rtf[i] == r'\' && i + 3 < n && rtf[i + 1] == "'") {
            i += 4;
          } else {
            i++;
          }
          skipped++;
        }
      } else if (!skip) {
        if (word == 'par' || word == 'line') {
          out.write('\n');
        } else if (word == 'tab') {
          out.write('\t');
        }
      }
      continue;
    }

    if (!skip) out.write(ch);
    i++;
  }
  return out.toString().replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
}

// ═══════════════════════════════════════════════════════════════════════════
// XML & JSON / JSONL Pretty Formatters
// ═══════════════════════════════════════════════════════════════════════════

/// Formats minified or dense XML into cleanly indented 2-space lines while
/// keeping inline leaf elements (`<name>value</name>`) compact.
String? prettyFormatXml(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || !trimmed.startsWith('<') || trimmed.length > 400000) {
    return null;
  }
  final tokenRe = RegExp(
    r'<!\[CDATA\[[\s\S]*?\]\]>|<!--[\s\S]*?-->|<\?[\s\S]*?\?>|<!DOCTYPE[\s\S]*?>|</[^>]+>|<[^!?/][^>]*>|[^<]+',
  );
  final tokens = tokenRe
      .allMatches(trimmed)
      .map((m) => m.group(0)!)
      .where((t) => t.trim().isNotEmpty)
      .toList();
  if (tokens.isEmpty) return null;

  final out = StringBuffer();
  var depth = 0;
  var i = 0;
  while (i < tokens.length) {
    if (out.length >= _kMaxPrettyXmlOutputChars) {
      out.writeln('<!-- … XML 格式化输出已达安全上限，其余内容已截断 -->');
      break;
    }
    final tok = tokens[i].trim();
    if (tok.startsWith('</')) {
      depth = math.max(0, depth - 1);
      final indentDepth = depth.clamp(0, _kMaxXmlIndentDepth);
      out.writeln('${_kXmlIndents[indentDepth]}$tok');
      i++;
      continue;
    }
    final indentDepth = depth.clamp(0, _kMaxXmlIndentDepth);
    final isSelfClosing = tok.endsWith('/>') ||
        tok.startsWith('<?') ||
        tok.startsWith('<!');
    if (tok.startsWith('<') && !isSelfClosing) {
      // Compact `<tag>short text</tag>` onto a single line when safe.
      if (i + 2 < tokens.length &&
          !tokens[i + 1].trim().startsWith('<') &&
          tokens[i + 2].trim().startsWith('</')) {
        final inner = tokens[i + 1].trim();
        if (!inner.contains('\n') && inner.length <= 120) {
          out.writeln('${_kXmlIndents[indentDepth]}$tok$inner${tokens[i + 2].trim()}');
          i += 3;
          continue;
        }
      }
      out.writeln('${_kXmlIndents[indentDepth]}$tok');
      depth++;
      i++;
      continue;
    }
    out.writeln('${_kXmlIndents[indentDepth]}$tok');
    i++;
  }
  final res = out.toString().trimRight();
  return res.isEmpty ? null : res;
}

/// Formats JSON or line-delimited JSONL / NDJSON into human-readable indented text.
String? prettyFormatJsonOrJsonl(String raw, {required bool isJsonl}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 400000) return null;
  const encoder = JsonEncoder.withIndent('  ');

  if (!isJsonl) {
    try {
      return encoder.convert(jsonDecode(trimmed));
    } catch (_) {
      // Fall through to JSONL detection in case file is multi-object NDJSON.
    }
  }

  final rawLines = trimmed.split('\n').where((l) => l.trim().isNotEmpty).toList();
  if (rawLines.isEmpty) return null;
  final formattedRecords = <String>[];
  var validCount = 0;
  final cap = math.min(rawLines.length, 300);
  for (var i = 0; i < cap; i++) {
    final line = rawLines[i].trim();
    try {
      final decoded = jsonDecode(line);
      validCount++;
      formattedRecords.add('// #${i + 1}\n${encoder.convert(decoded)}');
    } catch (_) {
      formattedRecords.add('// #${i + 1} (raw)\n$line');
    }
  }
  if (validCount == 0) return null;
  if (rawLines.length > cap) {
    formattedRecords.add('// … 其余 ${rawLines.length - cap} 条记录请在原始视图查看');
  }
  return formattedRecords.join('\n\n');
}

// ═══════════════════════════════════════════════════════════════════════════
// Binary Magic-Byte Signature Detector & Hex + ASCII Inspector
// ═══════════════════════════════════════════════════════════════════════════

/// Identifies common binary formats from leading magic bytes.
String detectBinaryMagicLabel(Uint8List bytes, {String? filename}) {
  bool startsWith(List<int> sig) {
    if (bytes.length < sig.length) return false;
    for (var i = 0; i < sig.length; i++) {
      if (bytes[i] != sig[i]) return false;
    }
    return true;
  }

  if (startsWith(const [0x25, 0x50, 0x44, 0x46, 0x2D])) return 'PDF Document (%PDF-)';
  if (startsWith(const [0x50, 0x4B, 0x03, 0x04])) return 'ZIP / OOXML Container (PK)';
  if (startsWith(const [0x1F, 0x8B])) return 'GZIP Compressed Stream';
  if (startsWith(const [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])) return '7-Zip Archive';
  if (startsWith(const [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07])) return 'RAR Archive';
  if (startsWith(const [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00])) return 'XZ Compressed Stream';
  if (startsWith(const [0x42, 0x5A, 0x68])) return 'BZIP2 Compressed Stream';
  if (startsWith(const [0x89, 0x50, 0x4E, 0x47])) return 'PNG Image';
  if (startsWith(const [0xFF, 0xD8, 0xFF])) return 'JPEG Image';
  if (startsWith(const [0x47, 0x49, 0x46, 0x38])) return 'GIF Image';
  if (startsWith(const [0x53, 0x51, 0x4C, 0x69, 0x74, 0x65, 0x20, 0x66, 0x6F, 0x72, 0x6D, 0x61, 0x74])) {
    return 'SQLite 3 Database';
  }
  if (startsWith(const [0x7F, 0x45, 0x4C, 0x46])) return 'ELF Binary Executable / Shared Library';
  if (startsWith(const [0x00, 0x61, 0x73, 0x6D])) return 'WebAssembly Module (.wasm)';
  if (startsWith(const [0xCA, 0xFE, 0xBA, 0xBE])) return 'Mach-O Universal / Java Class';
  if (startsWith(const [0xCF, 0xFA, 0xED, 0xFE]) || startsWith(const [0xFE, 0xED, 0xFA, 0xCF])) {
    return 'Mach-O 64-bit Binary';
  }
  if (startsWith(const [0x4D, 0x5A])) return 'Windows PE / DLL / EXE (MZ)';
  if (startsWith(const [0x64, 0x65, 0x78, 0x0A])) return 'Android Dalvik Executable (DEX)';
  if (startsWith(const [0x49, 0x44, 0x33]) || startsWith(const [0xFF, 0xFB])) return 'MP3 Audio';
  if (startsWith(const [0x66, 0x4C, 0x61, 0x43])) return 'FLAC Audio';
  if (startsWith(const [0x4F, 0x67, 0x67, 0x53])) return 'OGG Media Container';
  if (startsWith(const [0x1A, 0x45, 0xDF, 0xA3])) return 'Matroska / WebM Video (EBML)';
  if (startsWith(const [0x52, 0x49, 0x46, 0x46]) && bytes.length >= 12) {
    final fourcc = String.fromCharCodes(bytes.sublist(8, 12));
    if (fourcc == 'WAVE') return 'WAV Audio (RIFF/WAVE)';
    if (fourcc == 'WEBP') return 'WebP Image';
    if (fourcc == 'AVI ') return 'AVI Video';
    return 'RIFF Container ($fourcc)';
  }
  if (bytes.length >= 12 &&
      bytes[4] == 0x66 &&
      bytes[5] == 0x74 &&
      bytes[6] == 0x79 &&
      bytes[7] == 0x70) {
    return 'ISO Base Media (MP4 / M4A / MOV)';
  }
  if (startsWith(const [0x77, 0x4F, 0x46, 0x32])) return 'WOFF2 Web Font';
  if (startsWith(const [0x77, 0x4F, 0x46, 0x46])) return 'WOFF Web Font';
  if (startsWith(const [0x4F, 0x54, 0x54, 0x4F])) return 'OpenType Font (OTF)';
  if (startsWith(const [0x00, 0x01, 0x00, 0x00])) return 'TrueType Font (TTF)';
  if (startsWith(const [0xD0, 0xCF, 0x11, 0xE0])) return 'Microsoft Compound Document (OLE2)';

  final ext = (filename ?? '').split('.').last.toUpperCase();
  if (ext.isNotEmpty && ext.length <= 8 && !ext.contains('/')) {
    return '$ext Binary Data';
  }
  return 'Binary Data';
}

/// Formats leading bytes into clean 16-byte-per-row Hex + ASCII dump lines.
List<String> formatHexDumpLines(Uint8List bytes, {int maxBytes = 4096}) {
  final limit = math.min(bytes.length, maxBytes);
  final lines = <String>[];
  for (var off = 0; off < limit; off += 16) {
    final rowEnd = math.min(off + 16, limit);
    final sb = StringBuffer()
      ..write(off.toRadixString(16).padLeft(8, '0').toUpperCase())
      ..write('  ');
    for (var i = 0; i < 16; i++) {
      if (i == 8) sb.write(' ');
      if (off + i < rowEnd) {
        sb.write(bytes[off + i].toRadixString(16).padLeft(2, '0').toUpperCase());
        sb.write(' ');
      } else {
        sb.write('   ');
      }
    }
    sb.write(' |');
    for (var i = off; i < rowEnd; i++) {
      final b = bytes[i];
      sb.writeCharCode((b >= 0x20 && b <= 0x7E) ? b : 0x2E /* . */);
    }
    sb.write('|');
    lines.add(sb.toString());
  }
  return lines;
}
