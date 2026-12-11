import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class MiniAppHttpResponse {
  const MiniAppHttpResponse({
    required this.status,
    required this.statusText,
    required this.url,
    required this.headers,
    required this.bodyBytes,
  });

  final int status;
  final String statusText;
  final String url;
  final Map<String, String> headers;
  final Uint8List bodyBytes;

  bool get ok => status >= 200 && status < 300;
  String get bodyText => utf8.decode(bodyBytes, allowMalformed: true);
}

Future<MiniAppHttpResponse> miniAppHttpFetch(
  String url, {
  String method = 'GET',
  Map<String, String> headers = const {},
  Uint8List? bodyBytes,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    throw ArgumentError('仅支持 http:// 或 https:// 网络请求: $url');
  }
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    final req = await client.openUrl(method.toUpperCase(), uri).timeout(timeout);
    headers.forEach((k, v) {
      req.headers.set(k, v);
    });
    if (bodyBytes != null && bodyBytes.isNotEmpty) {
      req.contentLength = bodyBytes.length;
      req.add(bodyBytes);
    }
    final resp = await req.close().timeout(timeout);
    final chunks = <int>[];
    await for (final part in resp.timeout(timeout)) {
      chunks.addAll(part);
      if (chunks.length > 16 * 1024 * 1024) {
        throw StateError('响应体积超过 16 MB 安全上限');
      }
    }
    final respHeaders = <String, String>{};
    resp.headers.forEach((name, values) {
      respHeaders[name.toLowerCase()] = values.join(', ');
    });
    return MiniAppHttpResponse(
      status: resp.statusCode,
      statusText: resp.reasonPhrase,
      url: uri.toString(),
      headers: respHeaders,
      bodyBytes: Uint8List.fromList(chunks),
    );
  } finally {
    client.close(force: true);
  }
}

/// Real sandboxed filesystem rooted under `<systemTemp>/grassbag_miniapps/<safeAppId>/`
/// with strict path-traversal containment so Mini-Apps can read/write files safely.
class MiniAppFileSandbox {
  MiniAppFileSandbox(String appId)
      : _safeId = appId.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_').isEmpty
            ? 'default'
            : appId.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');

  final String _safeId;

  Directory get _rootDir =>
      Directory('${Directory.systemTemp.path}/grassbag_miniapps/$_safeId');

  String get rootPath => _rootDir.path;
  String get documentsPath => '${_rootDir.path}/Documents';
  String get tempPath => '${_rootDir.path}/tmp';

  String _resolveInsideSandbox(String rawPath) {
    final root = _rootDir.path.replaceAll('\\', '/');
    var p = rawPath.replaceAll('\\', '/').trim();
    if (p == root || p == '$root/') return root;
    if (p.startsWith('$root/')) {
      p = p.substring(root.length + 1);
    } else if (p.startsWith('/')) {
      p = p.replaceFirst(RegExp(r'^/+'), '');
    }
    final safeParts = <String>[];
    for (final seg in p.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (safeParts.isNotEmpty) safeParts.removeLast();
      } else {
        safeParts.add(seg);
      }
    }
    if (safeParts.isEmpty) return root;
    return '$root/${safeParts.join('/')}';
  }

  Future<void> _ensureBase() async {
    await Directory(documentsPath).create(recursive: true);
    await Directory(tempPath).create(recursive: true);
  }

  Future<bool> exists(String path) async {
    final resolved = _resolveInsideSandbox(path);
    return await File(resolved).exists() || await Directory(resolved).exists();
  }

  Future<bool> isDirectory(String path) async {
    return Directory(_resolveInsideSandbox(path)).exists();
  }

  Future<String> readAsString(String path) async {
    final file = File(_resolveInsideSandbox(path));
    if (!await file.exists()) {
      throw FileSystemException('文件不存在', path);
    }
    return file.readAsString();
  }

  Future<Uint8List> readAsBytes(String path) async {
    final file = File(_resolveInsideSandbox(path));
    if (!await file.exists()) {
      throw FileSystemException('文件不存在', path);
    }
    return file.readAsBytes();
  }

  Future<void> writeAsString(String path, String content) async {
    await _ensureBase();
    final file = File(_resolveInsideSandbox(path));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  Future<void> appendText(String path, String content) async {
    await _ensureBase();
    final file = File(_resolveInsideSandbox(path));
    await file.parent.create(recursive: true);
    await file.writeAsString(content, mode: FileMode.append);
  }

  Future<void> writeAsBytes(String path, Uint8List bytes) async {
    await _ensureBase();
    final file = File(_resolveInsideSandbox(path));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  Future<void> createDirectory(String path) async {
    await _ensureBase();
    await Directory(_resolveInsideSandbox(path)).create(recursive: true);
  }

  Future<List<String>> listContents(String path) async {
    await _ensureBase();
    final dir = Directory(_resolveInsideSandbox(path));
    if (!await dir.exists()) return const [];
    final names = <String>[];
    await for (final entity in dir.list(followLinks: false)) {
      final seg = entity.path.replaceAll('\\', '/').split('/').last;
      if (seg.isNotEmpty) names.add(seg);
    }
    names.sort();
    return names;
  }

  Future<void> remove(String path) async {
    final resolved = _resolveInsideSandbox(path);
    if (resolved == _rootDir.path.replaceAll('\\', '/')) return;
    final f = File(resolved);
    if (await f.exists()) {
      await f.delete();
      return;
    }
    final d = Directory(resolved);
    if (await d.exists()) {
      await d.delete(recursive: true);
    }
  }

  Future<void> copyFile(String src, String dst) async {
    final bytes = await readAsBytes(src);
    await writeAsBytes(dst, bytes);
  }

  Future<void> moveFile(String src, String dst) async {
    await copyFile(src, dst);
    await remove(src);
  }

  Future<Map<String, Object?>> stat(String path) async {
    final resolved = _resolveInsideSandbox(path);
    final st = await FileStat.stat(resolved);
    if (st.type == FileSystemEntityType.notFound) {
      return <String, Object?>{
        'exists': false,
        'isDirectory': false,
        'isFile': false,
        'size': 0,
      };
    }
    return <String, Object?>{
      'exists': true,
      'isDirectory': st.type == FileSystemEntityType.directory,
      'isFile': st.type == FileSystemEntityType.file,
      'size': st.size,
      'modifiedAt': st.modified.millisecondsSinceEpoch,
      'path': resolved,
    };
  }
}
