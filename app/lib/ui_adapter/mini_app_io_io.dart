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
  bool scriptImport = false,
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
    if (scriptImport) req.followRedirects = false;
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

  void _ensureBaseSync() {
    Directory(documentsPath).createSync(recursive: true);
    Directory(tempPath).createSync(recursive: true);
  }

  bool existsSync(String path) {
    final resolved = _resolveInsideSandbox(path);
    return File(resolved).existsSync() || Directory(resolved).existsSync();
  }

  bool isDirectorySync(String path) => Directory(_resolveInsideSandbox(path)).existsSync();

  String readAsStringSync(String path) {
    final file = File(_resolveInsideSandbox(path));
    if (!file.existsSync()) {
      throw FileSystemException('文件不存在', path);
    }
    return file.readAsStringSync();
  }

  Uint8List readAsBytesSync(String path) {
    final file = File(_resolveInsideSandbox(path));
    if (!file.existsSync()) {
      throw FileSystemException('文件不存在', path);
    }
    return file.readAsBytesSync();
  }

  void writeAsStringSync(String path, String content) {
    _ensureBaseSync();
    final file = File(_resolveInsideSandbox(path));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
  }

  void appendTextSync(String path, String content) {
    _ensureBaseSync();
    final file = File(_resolveInsideSandbox(path));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content, mode: FileMode.append);
  }

  void writeAsBytesSync(String path, Uint8List bytes) {
    _ensureBaseSync();
    final file = File(_resolveInsideSandbox(path));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes);
  }

  void createDirectorySync(String path) {
    _ensureBaseSync();
    Directory(_resolveInsideSandbox(path)).createSync(recursive: true);
  }

  List<String> listContentsSync(String path) {
    _ensureBaseSync();
    final dir = Directory(_resolveInsideSandbox(path));
    if (!dir.existsSync()) return const [];
    final names = <String>[];
    for (final entity in dir.listSync(followLinks: false)) {
      final seg = entity.path.replaceAll('\\', '/').split('/').last;
      if (seg.isNotEmpty) names.add(seg);
    }
    names.sort();
    return names;
  }

  void removeSync(String path) {
    final resolved = _resolveInsideSandbox(path);
    if (resolved == _rootDir.path.replaceAll('\\', '/')) return;
    final f = File(resolved);
    if (f.existsSync()) {
      f.deleteSync();
      return;
    }
    final d = Directory(resolved);
    if (d.existsSync()) {
      d.deleteSync(recursive: true);
    }
  }

  void copyFileSync(String src, String dst) {
    writeAsBytesSync(dst, readAsBytesSync(src));
  }

  void moveFileSync(String src, String dst) {
    copyFileSync(src, dst);
    removeSync(src);
  }

  Map<String, Object?> statSync(String path) {
    final resolved = _resolveInsideSandbox(path);
    final st = FileStat.statSync(resolved);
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

  /// Extracts bundled package files (source + binary data-URL assets) into `Script.directory`
  /// so real exported `.scripting` scripts accessing `Path.join(Script.directory, ...)` work seamlessly!
  Future<void> syncPackageFiles(Map<String, String> packageFiles) async {
    if (packageFiles.isEmpty) return;
    _ensureBaseSync();
    for (final entry in packageFiles.entries) {
      final rel = entry.key.trim();
      if (rel.isEmpty) continue;
      final val = entry.value;
      final target = '$rootPath/$rel';
      if (val.startsWith('data:') && val.contains(';base64,')) {
        try {
          final b64 = val.substring(val.indexOf(';base64,') + 8);
          writeAsBytesSync(target, base64Decode(b64));
          continue;
        } catch (_) {
          // Fall through to text write
        }
      }
      writeAsStringSync(target, val);
    }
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

/// Safely reads bytes from a local file inside a GrassBag Mini-App sandbox (up to 10MB).
Uint8List? miniAppReadLocalFileBytesSync(String path) {
  final clean = path.trim();
  if (clean.isEmpty) return null;
  try {
    final f = File(clean);
    if (!f.existsSync()) return null;
    final len = f.lengthSync();
    if (len <= 0 || len > 10 * 1024 * 1024) return null;
    return f.readAsBytesSync();
  } catch (_) {
    return null;
  }
}

/// Real cross-platform `dart:io` WebSocket handle for Android, iOS, macOS, Windows, and Linux.
class MiniAppWebSocketHandle {
  MiniAppWebSocketHandle.connect(
    String url, {
    List<String>? protocols,
    this.onOpen,
    this.onMessage,
    this.onError,
    this.onClose,
  }) {
    unawaited(_open(url, protocols));
  }

  final void Function()? onOpen;
  final void Function(Object data)? onMessage;
  final void Function(String error)? onError;
  final void Function(int code, String reason)? onClose;

  WebSocket? _socket;
  StreamSubscription<dynamic>? _sub;
  final List<Object> _pendingSends = <Object>[];
  int _readyState = 0; // 0=CONNECTING, 1=OPEN, 2=CLOSING, 3=CLOSED
  bool _closeRequested = false;
  int _pendingCloseCode = 1000;
  String _pendingCloseReason = '';

  int get readyState => _readyState;

  Future<void> _open(String url, List<String>? protocols) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || (uri.scheme != 'ws' && uri.scheme != 'wss')) {
      _readyState = 3;
      onError?.call('仅支持 ws:// 或 wss:// WebSocket 地址: $url');
      onClose?.call(1006, 'invalid_url');
      return;
    }
    try {
      final ws = await WebSocket.connect(uri.toString(), protocols: protocols)
          .timeout(const Duration(seconds: 15));
      if (_closeRequested) {
        _readyState = 3;
        await ws.close(_pendingCloseCode, _pendingCloseReason);
        onClose?.call(_pendingCloseCode, _pendingCloseReason);
        return;
      }
      _socket = ws;
      _readyState = 1;
      onOpen?.call();
      if (_pendingSends.isNotEmpty) {
        for (final item in List<Object>.of(_pendingSends)) {
          _sendDirect(ws, item);
        }
        _pendingSends.clear();
      }
      _sub = ws.listen(
        (dynamic data) {
          if (data is List<int>) {
            onMessage?.call(Uint8List.fromList(data));
          } else {
            onMessage?.call(data?.toString() ?? '');
          }
        },
        onError: (Object err) {
          onError?.call(err.toString());
        },
        onDone: () {
          _readyState = 3;
          onClose?.call(ws.closeCode ?? 1000, ws.closeReason ?? '');
        },
      );
    } catch (e) {
      _readyState = 3;
      onError?.call(e.toString());
      onClose?.call(1006, e.toString());
    }
  }

  void _sendDirect(WebSocket ws, Object data) {
    try {
      if (data is Uint8List) {
        ws.add(data);
      } else {
        ws.add(data.toString());
      }
    } catch (e) {
      onError?.call(e.toString());
    }
  }

  void send(Object data) {
    if (_readyState >= 2) return;
    final ws = _socket;
    if (ws == null) {
      if (_pendingSends.length < 64) _pendingSends.add(data);
      return;
    }
    _sendDirect(ws, data);
  }

  void close([int code = 1000, String reason = '']) {
    if (_readyState >= 2) return;
    _closeRequested = true;
    _pendingCloseCode = code;
    _pendingCloseReason = reason;
    _readyState = 2;
    final ws = _socket;
    if (ws != null) {
      unawaited(ws.close(code, reason).catchError((_) {}));
    } else {
      _readyState = 3;
      unawaited(_sub?.cancel());
    }
  }
}

/// Runs a non-interactive key-authenticated SSH command on desktop platforms (macOS/Linux/Windows).
Future<({bool ok, int exitCode, String stdout, String stderr})> miniAppRunSshCommand({
  required String host,
  int port = 22,
  required String username,
  required String command,
  String? identityFile,
  Duration timeout = const Duration(seconds: 20),
}) async {
  if (!(Platform.isMacOS || Platform.isLinux || Platform.isWindows)) {
    return (
      ok: false,
      exitCode: -1,
      stdout: '',
      stderr: '移动端沙盒不支持本地 ssh 子进程，请改用 GrassBag.host 宿主机或 DSH 通道执行远程命令',
    );
  }
  final args = <String>[
    '-o',
    'BatchMode=yes',
    '-o',
    'ConnectTimeout=8',
    '-o',
    'StrictHostKeyChecking=accept-new',
    '-p',
    port.toString(),
    if (identityFile != null && identityFile.trim().isNotEmpty) ...['-i', identityFile.trim()],
    '${username.trim()}@${host.trim()}',
    command,
  ];
  try {
    final res = await Process.run('ssh', args).timeout(timeout);
    return (
      ok: res.exitCode == 0,
      exitCode: res.exitCode,
      stdout: res.stdout?.toString() ?? '',
      stderr: res.stderr?.toString() ?? '',
    );
  } catch (e) {
    return (ok: false, exitCode: -1, stdout: '', stderr: e.toString());
  }
}

/// Installs or updates a GrassBag built-in Skill (`SKILL.md`) into local `$DSH_HOME/skills/<skillName>/SKILL.md`
/// (or `$HOME/.dsh/skills/<skillName>/SKILL.md`) on desktop platforms so every DSH preset discovers it automatically.
Future<({bool ok, String path, String? error})> miniAppInstallLocalDshSkill({
  required String skillName,
  required String markdown,
}) async {
  if (!(Platform.isMacOS || Platform.isLinux || Platform.isWindows)) {
    return (
      ok: false,
      path: '',
      error: '移动端由内置 Skill 引擎直接注入，无需写入桌面 ~/.dsh/skills 目录',
    );
  }
  try {
    final env = Platform.environment;
    final dshHome = (env['DSH_HOME'] ?? '').trim();
    final home = (env['HOME'] ?? env['USERPROFILE'] ?? '').trim();
    final baseDir = dshHome.isNotEmpty ? dshHome : (home.isNotEmpty ? '$home/.dsh' : '');
    if (baseDir.isEmpty) {
      return (ok: false, path: '', error: '无法定位本机 DSH 目录（HOME / DSH_HOME 未设置）');
    }
    final cleanName = skillName.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    if (cleanName.isEmpty) {
      return (ok: false, path: '', error: 'Skill 名称无效');
    }
    final targetDir = Directory('$baseDir/skills/$cleanName');
    await targetDir.create(recursive: true);
    final targetFile = File('${targetDir.path}/SKILL.md');
    await targetFile.writeAsString(markdown);
    return (ok: true, path: targetFile.path, error: null);
  } catch (e) {
    return (ok: false, path: '', error: e.toString());
  }
}
