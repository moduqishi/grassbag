import 'dart:io';
import 'dart:typed_data';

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
    final ext = fileName.contains('.') ? fileName.split('.').last : (isVideo ? 'mp4' : 'mp3');
    final safeExt = ext.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
    final finalExt = safeExt.isEmpty ? (isVideo ? 'mp4' : 'mp3') : safeExt;
    final dir = await Directory.systemTemp.createTemp('grassbag_media_');
    final mediaName = 'media.$finalExt';
    final mediaFile = File('${dir.path}${Platform.pathSeparator}$mediaName');
    await mediaFile.writeAsBytes(bytes, flush: true);

    final bg = isDark ? '#11151d' : '#f4f6fa';
    final fg = isDark ? '#e6edf3' : '#1f2937';
    final tag = isVideo
        ? '<video controls playsinline preload="metadata" style="width:100%;max-height:78vh;border-radius:12px;background:#000"><source src="$mediaName" type="$mimeType"></video>'
        : '<div style="width:100%;max-width:420px;text-align:center"><div style="font-size:14px;font-weight:600;margin-bottom:16px;word-break:break-all">$escapedTitle</div><audio controls preload="metadata" style="width:100%"><source src="$mediaName" type="$mimeType"></audio></div>';
    final html = '''<!doctype html>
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
