import 'dart:typed_data';

/// The in-memory capture backend produces a bounded, upright baseline JPEG from pixels.
/// Keep only the encoding tables, geometry and single scan. Never propagate
/// APP segments (including EXIF, GPS, XMP, embedded thumbnails), comments or
/// trailing payloads even when a platform encoder adds them automatically.
Uint8List? privateCameraJpeg(Uint8List bytes) {
  if (bytes.length > 4 * 1024 * 1024 ||
      bytes.length < 8 ||
      bytes[0] != 0xff ||
      bytes[1] != 0xd8) {
    return null;
  }
  final output = BytesBuilder()..add([0xff, 0xd8]);
  var frame = false;
  var tables = false;
  var i = 2;
  while (i + 4 <= bytes.length) {
    if (bytes[i] != 0xff) return null;
    final kind = bytes[i + 1];
    final length = (bytes[i + 2] << 8) | bytes[i + 3];
    final end = i + 2 + length;
    if (length < 2 || end > bytes.length) return null;
    if (kind == 0xfe || (kind >= 0xe0 && kind <= 0xef)) {
      i = end;
      continue;
    }
    if (kind == 0xc0) {
      if (frame || length < 11 || bytes[i + 4] != 8) return null;
      final height = (bytes[i + 5] << 8) | bytes[i + 6];
      final width = (bytes[i + 7] << 8) | bytes[i + 8];
      if (width < 1 || height < 1 || width > 2048 || height > 2048) return null;
      frame = true;
    } else if (kind == 0xdb) {
      tables = true;
    } else if (kind == 0xda) {
      if (!frame || !tables || length < 8) return null;
      // Only escaped bytes and restart markers may occur within the scan.
      for (var p = end; p + 1 < bytes.length; ++p) {
        if (bytes[p] != 0xff) continue;
        final code = bytes[++p];
        if (code == 0 || (code >= 0xd0 && code <= 0xd7)) continue;
        if (code != 0xd9 || p != bytes.length - 1 || p <= end + 1) return null;
        output.add(Uint8List.sublistView(bytes, i));
        return output.takeBytes();
      }
      return null;
    } else if (kind != 0xc4 && kind != 0xdd) {
      return null;
    }
    output.add(Uint8List.sublistView(bytes, i, end));
    i = end;
  }
  return null;
}
