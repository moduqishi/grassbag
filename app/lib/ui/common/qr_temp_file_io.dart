import 'dart:io';
import 'dart:typed_data';

const String kDefaultSafeMediaMimeType = 'application/octet-stream';

final RegExp _safeMediaMimeTypePattern = RegExp(
  r'^[a-z0-9][a-z0-9.+-]*/[a-z0-9][a-z0-9.+-]*$',
  caseSensitive: false,
);

/// Strictly validates and normalizes a media MIME type against an RFC-style
/// `type/subtype` allowlist to prevent HTML attribute injection.
String sanitizeMediaMimeType(
  String raw, {
  String fallback = kDefaultSafeMediaMimeType,
}) {
  final trimmed = raw.trim();
  if (trimmed.isNotEmpty &&
      trimmed.length <= 128 &&
      _safeMediaMimeTypePattern.hasMatch(trimmed)) {
    return trimmed.toLowerCase();
  }
  final safeFallback = fallback.trim();
  if (safeFallback.isNotEmpty &&
      safeFallback.length <= 128 &&
      _safeMediaMimeTypePattern.hasMatch(safeFallback)) {
    return safeFallback.toLowerCase();
  }
  return kDefaultSafeMediaMimeType;
}

/// Escapes HTML text and attribute metacharacters (`&`, `<`, `>`, `"`, `'`).
String escapeHtmlAttribute(String raw) {
  return raw
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
}

String _escapeRawHtmlTagsAndQuotes(String raw) {
  return raw
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
}

/// Sanitizes the file extension extracted from [fileName] to pure ASCII alphanumerics.
String sanitizeTempMediaExtension(String fileName, {required bool isVideo}) {
  final ext = fileName.contains('.') ? fileName.split('.').last : (isVideo ? 'mp4' : 'mp3');
  final safeExt = ext.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
  if (safeExt.isEmpty) {
    return isVideo ? 'mp4' : 'mp3';
  }
  return safeExt.length > 16 ? safeExt.substring(0, 16) : safeExt;
}

/// Builds the local `player.html` document with strict MIME allowlisting and
/// HTML attribute/text escaping for every interpolated value.
String buildTempPreviewMediaHtml({
  required String mediaSrc,
  required String mimeType,
  required bool isVideo,
  required bool isDark,
  required String title,
  bool titleAlreadyEscaped = false,
}) {
  final safeMime = escapeHtmlAttribute(sanitizeMediaMimeType(mimeType));
  final cleanedSrc = mediaSrc.replaceAll(RegExp(r'[\r\n\x00]'), '').trim();
  final safeSrc = escapeHtmlAttribute(
    cleanedSrc.isEmpty ? (isVideo ? 'media.mp4' : 'media.mp3') : cleanedSrc,
  );
  final safeTitle =
      titleAlreadyEscaped ? _escapeRawHtmlTagsAndQuotes(title) : escapeHtmlAttribute(title);
  final bg = isDark ? '#11151d' : '#f4f6fa';
  final fg = isDark ? '#e6edf3' : '#1f2937';
  final tag = isVideo
      ? '<video controls playsinline preload="metadata" style="width:100%;max-height:78vh;border-radius:12px;background:#000"><source src="$safeSrc" type="$safeMime"></video>'
      : '<div style="width:100%;max-width:420px;text-align:center"><div style="font-size:14px;font-weight:600;margin-bottom:16px;word-break:break-all">$safeTitle</div><audio controls preload="metadata" style="width:100%"><source src="$safeSrc" type="$safeMime"></audio></div>';
  return '''<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<style>
  html,body{margin:0;padding:0;width:100%;height:100%;background:$bg;color:$fg;font-family:-apple-system,sans-serif;}
  body{display:flex;align-items:center;justify-content:center;padding:18px;box-sizing:border-box;}
</style>
</head>
<body>$tag</body>
</html>''';
}

Future<String?> writeTempQrImageFile(Uint8List bytes, String fileName) async {
  try {
    final ext = fileName.contains('.') ? fileName.split('.').last : 'png';
    final safeExt = ext.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
    final file = File(
      '${Directory.systemTemp.path}/grassbag_qr_${DateTime.now().microsecondsSinceEpoch}.${safeExt.isEmpty ? 'png' : safeExt}',
    );
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  } catch (_) {
    return null;
  }
}

Future<void> deleteTempQrImageFile(String? path) async {
  if (path == null || path.isEmpty) return;
  try {
    final f = File(path);
    if (await f.exists()) await f.delete();
  } catch (_) {}
}

Future<({String dirPath, String htmlPath})?> writeTempPreviewMediaBundle({
  required Uint8List bytes,
  required String fileName,
  required String mimeType,
  required bool isVideo,
  required bool isDark,
  required String escapedTitle,
}) async {
  try {
    final finalExt = sanitizeTempMediaExtension(fileName, isVideo: isVideo);
    final dir = await Directory.systemTemp.createTemp('grassbag_media_');
    final mediaName = 'media.$finalExt';
    final mediaFile = File('${dir.path}${Platform.pathSeparator}$mediaName');
    await mediaFile.writeAsBytes(bytes, flush: true);

    final html = buildTempPreviewMediaHtml(
      mediaSrc: mediaName,
      mimeType: mimeType,
      isVideo: isVideo,
      isDark: isDark,
      title: escapedTitle,
      titleAlreadyEscaped: true,
    );
    final htmlFile = File('${dir.path}${Platform.pathSeparator}player.html');
    await htmlFile.writeAsString(html, flush: true);
    return (dirPath: dir.path, htmlPath: htmlFile.path);
  } catch (_) {
    return null;
  }
}

Future<void> deleteTempPreviewMediaDir(String? dirPath) async {
  if (dirPath == null || dirPath.isEmpty) return;
  try {
    final dir = Directory(dirPath);
    if (await dir.exists()) await dir.delete(recursive: true);
  } catch (_) {}
}
