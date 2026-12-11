import 'dart:convert';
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
  throw UnsupportedError('当前 Web 运行环境暂不支持原生 Socket 直连 fetch，请通过宿主网络接口访问。');
}

/// Pure in-memory virtual sandboxed filesystem (used on Web & headless tests).
class MiniAppFileSandbox {
  MiniAppFileSandbox(this.appId);

  final String appId;
  final Map<String, Uint8List> _files = <String, Uint8List>{};
  final Set<String> _dirs = <String>{''};

  String get rootPath => '/sandbox/$appId';
  String get documentsPath => '$rootPath/Documents';
  String get tempPath => '$rootPath/tmp';

  String _norm(String raw) {
    var p = raw.replaceAll('\\', '/').trim();
    if (p.startsWith(documentsPath)) {
      p = p.substring(documentsPath.length);
    } else if (p.startsWith(tempPath)) {
      p = 'tmp/${p.substring(tempPath.length)}';
    } else if (p.startsWith(rootPath)) {
      p = p.substring(rootPath.length);
    }
    final parts = <String>[];
    for (final seg in p.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(seg);
      }
    }
    return parts.join('/');
  }

  Future<bool> exists(String path) async {
    final k = _norm(path);
    return _files.containsKey(k) || _dirs.contains(k);
  }

  Future<bool> isDirectory(String path) async => _dirs.contains(_norm(path));

  Future<String> readAsString(String path) async {
    final bytes = await readAsBytes(path);
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<Uint8List> readAsBytes(String path) async {
    final k = _norm(path);
    final data = _files[k];
    if (data == null) {
      throw StateError('文件不存在: $path');
    }
    return Uint8List.fromList(data);
  }

  Future<void> writeAsString(String path, String content) async {
    await writeAsBytes(path, Uint8List.fromList(utf8.encode(content)));
  }

  Future<void> appendText(String path, String content) async {
    final k = _norm(path);
    final prev = _files[k];
    final add = utf8.encode(content);
    if (prev == null) {
      await writeAsBytes(path, Uint8List.fromList(add));
    } else {
      final merged = Uint8List(prev.length + add.length)
        ..setAll(0, prev)
        ..setAll(prev.length, add);
      await writeAsBytes(path, merged);
    }
  }

  Future<void> writeAsBytes(String path, Uint8List bytes) async {
    final k = _norm(path);
    final slash = k.lastIndexOf('/');
    if (slash > 0) {
      await createDirectory(k.substring(0, slash));
    }
    _files[k] = Uint8List.fromList(bytes);
  }

  Future<void> createDirectory(String path) async {
    final k = _norm(path);
    if (k.isEmpty) return;
    final parts = k.split('/');
    var acc = '';
    for (final p in parts) {
      acc = acc.isEmpty ? p : '$acc/$p';
      _dirs.add(acc);
    }
  }

  Future<List<String>> listContents(String path) async {
    final prefix = _norm(path);
    final result = <String>{};
    void collect(String key) {
      if (key.isEmpty || key == prefix) return;
      if (prefix.isEmpty) {
        result.add(key.split('/').first);
      } else if (key.startsWith('$prefix/')) {
        final rest = key.substring(prefix.length + 1);
        if (rest.isNotEmpty) result.add(rest.split('/').first);
      }
    }

    for (final f in _files.keys) {
      collect(f);
    }
    for (final d in _dirs) {
      collect(d);
    }
    final list = result.toList()..sort();
    return list;
  }

  Future<void> remove(String path) async {
    final k = _norm(path);
    _files.remove(k);
    _dirs.remove(k);
    if (k.isNotEmpty) {
      _files.removeWhere((fk, _) => fk.startsWith('$k/'));
      _dirs.removeWhere((dk) => dk.startsWith('$k/'));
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
    final k = _norm(path);
    if (_files.containsKey(k)) {
      return <String, Object?>{
        'exists': true,
        'isDirectory': false,
        'isFile': true,
        'size': _files[k]!.length,
        'path': k,
      };
    }
    if (_dirs.contains(k)) {
      return <String, Object?>{
        'exists': true,
        'isDirectory': true,
        'isFile': false,
        'size': 0,
        'path': k,
      };
    }
    return <String, Object?>{'exists': false, 'isDirectory': false, 'isFile': false, 'size': 0};
  }
}
