import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

@JS('window')
external JSObject get _window;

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

/// Real browser `window.fetch` implementation for Web Mini-Apps & remote `.scripting` URL import.
Future<MiniAppHttpResponse> miniAppHttpFetch(
  String url, {
  String method = 'GET',
  bool scriptImport = false,
  Map<String, String> headers = const {},
  Uint8List? bodyBytes,
  Duration timeout = const Duration(seconds: 20),
  int maxRedirects = 5,
  bool treatInitialHostAsExternalForTest = false,
}) async {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    throw ArgumentError('仅支持 http:// 或 https:// 网络请求: $url');
  }
  final init = JSObject();
  if (scriptImport) {
    init.setProperty('redirect'.toJS, 'error'.toJS);
    init.setProperty('credentials'.toJS, 'omit'.toJS);
    init.setProperty('referrerPolicy'.toJS, 'no-referrer'.toJS);
  }
  init.setProperty('method'.toJS, method.toUpperCase().toJS);
  if (headers.isNotEmpty) {
    final hdrs = JSObject();
    headers.forEach((k, v) {
      hdrs.setProperty(k.toJS, v.toJS);
    });
    init.setProperty('headers'.toJS, hdrs);
  }
  if (bodyBytes != null &&
      bodyBytes.isNotEmpty &&
      method.toUpperCase() != 'GET' &&
      method.toUpperCase() != 'HEAD') {
    init.setProperty('body'.toJS, bodyBytes.toJS);
  }

  final resp = await _window
      .callMethod<JSPromise<JSObject>>('fetch'.toJS, uri.toString().toJS, init)
      .toDart
      .timeout(timeout);

  final status = (resp.getProperty<JSNumber?>('status'.toJS)?.toDartInt) ?? 200;
  final statusText = resp.getProperty<JSAny?>('statusText'.toJS)?.dartify()?.toString() ?? '';
  final finalUrl = resp.getProperty<JSAny?>('url'.toJS)?.dartify()?.toString() ?? uri.toString();

  final respHeaders = <String, String>{};
  final rawHeaders = resp.getProperty<JSObject?>('headers'.toJS);
  if (rawHeaders != null) {
    try {
      rawHeaders.callMethod<JSAny?>(
        'forEach'.toJS,
        ((JSAny? value, JSAny? key) {
          final k = key?.dartify()?.toString().toLowerCase() ?? '';
          final v = value?.dartify()?.toString() ?? '';
          if (k.isNotEmpty) respHeaders[k] = v;
        }).toJS,
      );
    } catch (_) {}
  }

  if (scriptImport) {
    const limit = 16 * 1024 * 1024;
    final body = resp.getProperty<JSObject?>('body'.toJS);
    if (body == null) throw StateError('下载响应为空');
    final reader = body.callMethod<JSObject>('getReader'.toJS);
    final output = BytesBuilder(copy: false);
    final elapsed = Stopwatch()..start();
    try {
      while (true) {
        final remaining = timeout - elapsed.elapsed;
        if (remaining <= Duration.zero) throw TimeoutException('下载超时');
        final next =
            await reader.callMethod<JSPromise<JSObject>>('read'.toJS).toDart.timeout(remaining);
        if (next.getProperty<JSBoolean>('done'.toJS).toDart) break;
        final chunk = next.getProperty<JSUint8Array>('value'.toJS).toDart;
        if (output.length + chunk.length > limit) throw StateError('下载超过 16 MiB');
        output.add(chunk);
      }
    } finally {
      reader.callMethod<JSAny?>('cancel'.toJS);
    }
    return MiniAppHttpResponse(
        status: status,
        statusText: statusText,
        url: finalUrl,
        headers: respHeaders,
        bodyBytes: output.takeBytes());
  }
  final buf = await resp.callMethod<JSPromise<JSArrayBuffer>>('arrayBuffer'.toJS).toDart.timeout(timeout);
  final bytes = Uint8List.fromList(buf.toDart.asUint8List());
  return MiniAppHttpResponse(
    status: status,
    statusText: statusText,
    url: finalUrl,
    headers: respHeaders,
    bodyBytes: bytes,
  );
}

/// Real browser `window.WebSocket` handle for Web Mini-Apps.
class MiniAppWebSocketHandle {
  MiniAppWebSocketHandle.connect(
    String url, {
    List<String>? protocols,
    this.onOpen,
    this.onMessage,
    this.onError,
    this.onClose,
  }) {
    try {
      final ctor = _window.getProperty<JSFunction>('WebSocket'.toJS);
      final ws = (protocols != null && protocols.isNotEmpty)
          ? ctor.callAsConstructor<JSObject>(
              url.toJS,
              [for (final p in protocols) p.toJS].toJS,
            )
          : ctor.callAsConstructor<JSObject>(url.toJS);
      _ws = ws;
      ws.setProperty('binaryType'.toJS, 'arraybuffer'.toJS);
      ws.setProperty(
        'onopen'.toJS,
        ((JSAny? _) {
          _readyState = 1;
          onOpen?.call();
        }).toJS,
      );
      ws.setProperty(
        'onmessage'.toJS,
        ((JSObject evt) {
          final raw = evt.getProperty<JSAny?>('data'.toJS);
          if (raw != null && raw.isA<JSArrayBuffer>()) {
            onMessage?.call(Uint8List.fromList((raw as JSArrayBuffer).toDart.asUint8List()));
          } else {
            onMessage?.call(raw?.dartify()?.toString() ?? '');
          }
        }).toJS,
      );
      ws.setProperty(
        'onerror'.toJS,
        ((JSAny? _) {
          onError?.call('WebSocket 连接发生错误');
        }).toJS,
      );
      ws.setProperty(
        'onclose'.toJS,
        ((JSObject evt) {
          _readyState = 3;
          final code = (evt.getProperty<JSNumber?>('code'.toJS)?.toDartInt) ?? 1000;
          final reason = evt.getProperty<JSAny?>('reason'.toJS)?.dartify()?.toString() ?? '';
          onClose?.call(code, reason);
        }).toJS,
      );
    } catch (e) {
      _readyState = 3;
      scheduleMicrotask(() {
        onError?.call(e.toString());
        onClose?.call(1006, e.toString());
      });
    }
  }

  final void Function()? onOpen;
  final void Function(Object data)? onMessage;
  final void Function(String error)? onError;
  final void Function(int code, String reason)? onClose;

  JSObject? _ws;
  int _readyState = 0;

  int get readyState {
    final ws = _ws;
    if (ws == null) return _readyState;
    return (ws.getProperty<JSNumber?>('readyState'.toJS)?.toDartInt) ?? _readyState;
  }

  void send(Object data) {
    final ws = _ws;
    if (ws == null) return;
    if (data is Uint8List) {
      ws.callMethod<JSAny?>('send'.toJS, data.toJS);
    } else {
      ws.callMethod<JSAny?>('send'.toJS, data.toString().toJS);
    }
  }

  void close([int code = 1000, String reason = '']) {
    final ws = _ws;
    if (ws == null || readyState >= 2) return;
    _readyState = 2;
    try {
      ws.callMethod<JSAny?>('close'.toJS, code.toJS, reason.toJS);
    } catch (_) {
      _readyState = 3;
    }
  }
}

final RegExp _kWebSshHostAllowlist = RegExp(r'^[A-Za-z0-9._:\[\]-]+$');
final RegExp _kWebSshUserAllowlist = RegExp(r'^[A-Za-z0-9._-]+$');

List<String> buildValidatedMiniAppSshArgs({
  required String host,
  int port = 22,
  required String username,
  required String command,
  String? identityFile,
  String? sandboxRoot,
}) {
  final cleanHost = host.trim();
  if (cleanHost.isEmpty ||
      cleanHost.startsWith('-') ||
      !_kWebSshHostAllowlist.hasMatch(cleanHost)) {
    throw ArgumentError.value(host, 'host', 'SSH host 包含非法字符或前导连字符，已拦截');
  }
  final cleanUser = username.trim();
  if (cleanUser.isEmpty ||
      cleanUser.startsWith('-') ||
      !_kWebSshUserAllowlist.hasMatch(cleanUser)) {
    throw ArgumentError.value(username, 'username', 'SSH username 包含非法字符或前导连字符，已拦截');
  }
  if (port < 1 || port > 65535) {
    throw ArgumentError.value(port, 'port', 'SSH port 必须在 1..65535 范围内');
  }
  if (command.contains('\u0000')) {
    throw ArgumentError.value(command, 'command', 'SSH command 包含非法空字节');
  }
  if (identityFile != null && identityFile.trim().isNotEmpty) {
    final cleanId = identityFile.trim();
    if (cleanId.startsWith('-') ||
        cleanId.contains('\u0000') ||
        RegExp(r'[\r\n]').hasMatch(cleanId) ||
        sandboxRoot == null ||
        sandboxRoot.trim().isEmpty) {
      throw ArgumentError.value(identityFile, 'identityFile', 'SSH identityFile 路径非法');
    }
  }
  return <String>[
    '-o',
    'BatchMode=yes',
    '-o',
    'ConnectTimeout=8',
    '-o',
    'StrictHostKeyChecking=accept-new',
    '-o',
    'PermitLocalCommand=no',
    '-o',
    'ProxyCommand=none',
    '-p',
    port.toString(),
    '--',
    '$cleanUser@$cleanHost',
    command,
  ];
}

Future<({bool ok, int exitCode, String stdout, String stderr})> miniAppRunSshCommand({
  required String host,
  int port = 22,
  required String username,
  required String command,
  String? identityFile,
  String? sandboxRoot,
  Duration timeout = const Duration(seconds: 20),
}) async {
  try {
    buildValidatedMiniAppSshArgs(
      host: host,
      port: port,
      username: username,
      command: command,
      identityFile: identityFile,
      sandboxRoot: sandboxRoot,
    );
  } on ArgumentError catch (e) {
    return (ok: false, exitCode: -1, stdout: '', stderr: e.toString());
  }
  return (
    ok: false,
    exitCode: -1,
    stdout: '',
    stderr: 'Web 浏览器沙盒不支持原生 SSH 进程，请改用 GrassBag.host 或 WebSocket / HTTPS 接口',
  );
}

String _sandboxIdHash(String input) {
  final bytes = utf8.encode(input);
  var h1 = 0x811c9dc5;
  var h2 = 0x9e3779b9;
  for (var i = 0; i < bytes.length; i++) {
    final b = bytes[i];
    h1 ^= b;
    h1 = (h1 * 0x01000193) & 0xffffffff;
    h2 ^= b ^ ((i * 31) & 0xff);
    h2 = (h2 * 0x01000193) & 0xffffffff;
  }
  return '${h1.toRadixString(16).padLeft(8, '0')}${h2.toRadixString(16).padLeft(8, '0')}';
}

String _sanitizeSandboxAppId(String appId) {
  final trimmed = appId.trim();
  if (trimmed.isEmpty) {
    return 'app_${_sandboxIdHash(appId)}';
  }
  final cleaned = trimmed.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
  if (cleaned.isEmpty ||
      cleaned == '.' ||
      cleaned == '..' ||
      cleaned.contains('..') ||
      cleaned.startsWith('.') ||
      cleaned.endsWith('.') ||
      cleaned.length > 96) {
    return 'app_${_sandboxIdHash(appId)}';
  }
  return cleaned;
}

/// Sandboxed virtual filesystem for Web Mini-Apps (backed in-memory with per-app isolation).
class MiniAppFileSandbox {
  MiniAppFileSandbox(this.appId) : _safeId = _sanitizeSandboxAppId(appId);

  final String appId;
  final String _safeId;
  final Map<String, Uint8List> _files = <String, Uint8List>{};
  final Set<String> _dirs = <String>{''};

  String get rootPath => '/sandbox/$_safeId';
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

  Future<bool> exists(String path) async => existsSync(path);
  Future<bool> isDirectory(String path) async => isDirectorySync(path);
  Future<String> readAsString(String path) async => readAsStringSync(path);
  Future<Uint8List> readAsBytes(String path) async => readAsBytesSync(path);
  Future<void> writeAsString(String path, String content) async => writeAsStringSync(path, content);
  Future<void> appendText(String path, String content) async => appendTextSync(path, content);
  Future<void> writeAsBytes(String path, Uint8List bytes) async => writeAsBytesSync(path, bytes);
  Future<void> createDirectory(String path) async => createDirectorySync(path);
  Future<List<String>> listContents(String path) async => listContentsSync(path);
  Future<void> remove(String path) async => removeSync(path);
  Future<void> purgeSandbox() async {
    _files.clear();
    _dirs.clear();
  }
  Future<void> copyFile(String src, String dst) async => copyFileSync(src, dst);
  Future<void> moveFile(String src, String dst) async => moveFileSync(src, dst);

  bool existsSync(String path) {
    final k = _norm(path);
    return _files.containsKey(k) || _dirs.contains(k);
  }

  bool isDirectorySync(String path) => _dirs.contains(_norm(path));

  String readAsStringSync(String path) => utf8.decode(readAsBytesSync(path), allowMalformed: true);

  Uint8List readAsBytesSync(String path) {
    final k = _norm(path);
    final data = _files[k];
    if (data == null) throw StateError('文件不存在: $path');
    return Uint8List.fromList(data);
  }

  void writeAsStringSync(String path, String content) =>
      writeAsBytesSync(path, Uint8List.fromList(utf8.encode(content)));

  void appendTextSync(String path, String content) {
    final k = _norm(path);
    final prev = _files[k];
    final add = utf8.encode(content);
    if (prev == null) {
      writeAsBytesSync(path, Uint8List.fromList(add));
    } else {
      final merged = Uint8List(prev.length + add.length)
        ..setAll(0, prev)
        ..setAll(prev.length, add);
      writeAsBytesSync(path, merged);
    }
  }

  void writeAsBytesSync(String path, Uint8List bytes) {
    final k = _norm(path);
    final slash = k.lastIndexOf('/');
    if (slash > 0) createDirectorySync(k.substring(0, slash));
    _files[k] = Uint8List.fromList(bytes);
  }

  void createDirectorySync(String path) {
    final k = _norm(path);
    if (k.isEmpty) return;
    final parts = k.split('/');
    var acc = '';
    for (final p in parts) {
      acc = acc.isEmpty ? p : '$acc/$p';
      _dirs.add(acc);
    }
  }

  List<String> listContentsSync(String path) {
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

  void removeSync(String path) {
    final k = _norm(path);
    _files.remove(k);
    _dirs.remove(k);
    if (k.isNotEmpty) {
      _files.removeWhere((fk, _) => fk.startsWith('$k/'));
      _dirs.removeWhere((dk) => dk.startsWith('$k/'));
    }
  }

  void copyFileSync(String src, String dst) => writeAsBytesSync(dst, readAsBytesSync(src));

  void moveFileSync(String src, String dst) {
    copyFileSync(src, dst);
    removeSync(src);
  }

  Map<String, Object?> statSync(String path) {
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

  Future<void> syncPackageFiles(Map<String, String> packageFiles) async {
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
        } catch (_) {}
      }
      writeAsStringSync(target, val);
    }
  }

  Future<Map<String, Object?>> stat(String path) async => statSync(path);
}

Uint8List? miniAppReadLocalFileBytesSync(
  String path, {
  required String sandboxRoot,
}) =>
    null;

Future<({bool ok, String path, String? error})> miniAppInstallLocalDshSkill({
  required String skillName,
  required String markdown,
}) async {
  return (
    ok: false,
    path: '',
    error: 'Web 端由内置 Skill 引擎直接随请求注入，支持任意预设与模型使用',
  );
}
