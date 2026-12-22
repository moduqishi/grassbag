import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../kernel/agent_kernel_port.dart';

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
  int maxRedirects = 5,
  MiniAppAbortSignal? signal,
  bool treatInitialHostAsExternalForTest = false,
}) async {
  if (signal != null && signal.aborted) {
    throw signal.reason ?? StateError('AbortError: 请求已中止');
  }
  throw UnsupportedError('当前 Web 运行环境暂不支持原生 Socket 直连 fetch，请通过宿主网络接口访问。');
}

/// Default maximum total bytes permitted for a streaming HTTP response (64 MiB).
const int kMiniAppHttpMaxStreamBytes = 64 * 1024 * 1024;

/// Maximum buffered bytes permitted for a single SSE event frame (2 MiB).
const int kMiniAppSseMaxEventBytes = 2 * 1024 * 1024;

/// Default maximum total bytes permitted for a single SSE connection (64 MiB).
const int kMiniAppSseMaxStreamBytes = 64 * 1024 * 1024;

/// Lightweight Web-compatible abort signal for cancelling streaming HTTP & SSE requests.
class MiniAppAbortSignal {
  bool _aborted = false;
  Object? _reason;
  final List<void Function(Object? reason)> _listeners =
      <void Function(Object? reason)>[];

  bool get aborted => _aborted;
  Object? get reason => _reason;

  void addListener(void Function(Object? reason) listener) {
    if (_aborted) {
      listener(_reason);
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function(Object? reason) listener) {
    _listeners.remove(listener);
  }

  void abort([Object? reason]) {
    if (_aborted) return;
    _aborted = true;
    _reason = reason ?? StateError('AbortError: 请求已中止');
    final copy = List<void Function(Object? reason)>.of(_listeners);
    _listeners.clear();
    for (final fn in copy) {
      try {
        fn(_reason);
      } catch (_) {}
    }
  }
}

/// Progressive chunked HTTP response handle.
class MiniAppStreamingHttpResponse {
  MiniAppStreamingHttpResponse({
    required this.status,
    required this.statusText,
    required this.url,
    required this.headers,
    required this.bodyStream,
    required Future<void> Function() onCancel,
    required bool Function() isClosed,
  })  : _onCancel = onCancel,
        _isClosed = isClosed;

  final int status;
  final String statusText;
  final String url;
  final Map<String, String> headers;
  final Stream<Uint8List> bodyStream;
  final Future<void> Function() _onCancel;
  final bool Function() _isClosed;

  bool get ok => status >= 200 && status < 300;
  bool get isClosed => _isClosed();

  Future<void> cancel() => _onCancel();

  void close() {
    unawaited(cancel());
  }

  Future<Uint8List> collectBytes({
    int maxBytes = 16 * 1024 * 1024,
  }) async {
    final limit = maxBytes < 1 ? 1 : maxBytes;
    final builder = BytesBuilder(copy: false);
    await for (final chunk in bodyStream) {
      if (builder.length + chunk.length > limit) {
        await cancel();
        throw StateError('响应体积超过 $limit bytes 安全上限');
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }
}

/// Standard WHATWG Server-Sent Event frame.
class MiniAppSseEvent {
  const MiniAppSseEvent({
    required this.type,
    required this.data,
    this.id,
    this.lastEventId = '',
    this.retryMs,
    this.origin,
  });

  final String type;
  final String data;
  final String? id;
  final String lastEventId;
  final int? retryMs;
  final String? origin;
}

class _StubSseStringSink implements Sink<String> {
  _StubSseStringSink(this._onChunk);
  final void Function(String chunk) _onChunk;

  @override
  void add(String data) {
    if (data.isNotEmpty) _onChunk(data);
  }

  @override
  void close() {}
}

/// Incremental WHATWG-compliant Server-Sent Events (SSE) frame parser.
class MiniAppSseParser {
  MiniAppSseParser({
    required this.onEvent,
    this.onComment,
    this.onRetryChanged,
    this.origin,
    String initialLastEventId = '',
    this.maxEventBytes = kMiniAppSseMaxEventBytes,
  }) : _lastEventId = initialLastEventId {
    _utf8Sink = utf8.decoder.startChunkedConversion(
      StringConversionSink.from(_StubSseStringSink(_onDecodedText)),
    );
  }

  final void Function(MiniAppSseEvent event) onEvent;
  final void Function(String comment)? onComment;
  final void Function(int retryMs)? onRetryChanged;
  final String? origin;
  final int maxEventBytes;

  late final ByteConversionSink _utf8Sink;
  final StringBuffer _lineBuffer = StringBuffer();
  final List<String> _dataLines = <String>[];
  String _eventType = '';
  String _lastEventId;
  int? _retryMs;
  bool _hasData = false;
  bool _seenFirstChar = false;
  bool _pendingCr = false;
  int _bufferedEventBytes = 0;
  int _currentLineBytes = 0;

  String get lastEventId => _lastEventId;
  int? get retryMs => _retryMs;

  void addBytes(List<int> bytes) {
    if (bytes.isEmpty) return;
    _utf8Sink.add(bytes);
  }

  void addText(String text) {
    if (text.isEmpty) return;
    _onDecodedText(text);
  }

  void close() {
    _utf8Sink.close();
  }

  void _checkFrameLimit(int additionalBytes) {
    final limit = maxEventBytes < 1 ? 1 : maxEventBytes;
    if (_bufferedEventBytes + _currentLineBytes + additionalBytes > limit) {
      throw StateError('SSE 单帧事件体积超过 $limit bytes 安全上限');
    }
  }

  void _onDecodedText(String chunk) {
    var start = 0;
    if (!_seenFirstChar && chunk.isNotEmpty) {
      _seenFirstChar = true;
      if (chunk.codeUnitAt(0) == 0xFEFF) {
        start = 1;
      }
    }
    var segmentStart = start;
    for (var i = start; i < chunk.length; i++) {
      final code = chunk.codeUnitAt(i);
      if (_pendingCr) {
        _pendingCr = false;
        if (code == 0x0A) {
          segmentStart = i + 1;
          continue;
        }
      }
      if (code == 0x0D || code == 0x0A) {
        if (i > segmentStart) {
          final slice = chunk.substring(segmentStart, i);
          final sliceBytes = utf8.encode(slice).length;
          _checkFrameLimit(sliceBytes);
          _currentLineBytes += sliceBytes;
          _lineBuffer.write(slice);
        }
        final line = _lineBuffer.toString();
        _lineBuffer.clear();
        _currentLineBytes = 0;
        _processLine(line);
        _pendingCr = code == 0x0D;
        segmentStart = i + 1;
      }
    }
    if (segmentStart < chunk.length) {
      final tail = chunk.substring(segmentStart);
      final tailBytes = utf8.encode(tail).length;
      _checkFrameLimit(tailBytes);
      _currentLineBytes += tailBytes;
      _lineBuffer.write(tail);
    }
  }

  void _processLine(String line) {
    if (line.isEmpty) {
      _dispatchEvent();
      return;
    }
    if (line.startsWith(':')) {
      onComment?.call(line.substring(1));
      return;
    }
    final colonIdx = line.indexOf(':');
    final String field;
    String value;
    if (colonIdx == -1) {
      field = line;
      value = '';
    } else {
      field = line.substring(0, colonIdx);
      value = line.substring(colonIdx + 1);
      if (value.startsWith(' ')) {
        value = value.substring(1);
      }
    }

    switch (field) {
      case 'event':
        _eventType = value;
      case 'data':
        final bytesLen = utf8.encode(value).length + (_dataLines.isEmpty ? 0 : 1);
        _checkFrameLimit(bytesLen);
        _bufferedEventBytes += bytesLen;
        _dataLines.add(value);
        _hasData = true;
      case 'id':
        if (!value.contains('\u0000')) {
          _lastEventId = value;
        }
      case 'retry':
        if (value.isNotEmpty && RegExp(r'^[0-9]+$').hasMatch(value)) {
          final parsed = int.tryParse(value);
          if (parsed != null && parsed >= 0) {
            _retryMs = parsed;
            onRetryChanged?.call(parsed);
          }
        }
      default:
        break;
    }
  }

  void _dispatchEvent() {
    if (!_hasData) {
      _eventType = '';
      _bufferedEventBytes = 0;
      return;
    }
    final eventType = _eventType.isEmpty ? 'message' : _eventType;
    final payload = _dataLines.join('\n');
    final id = _lastEventId.isEmpty ? null : _lastEventId;
    final lastId = _lastEventId;
    final retry = _retryMs;

    _dataLines.clear();
    _eventType = '';
    _hasData = false;
    _bufferedEventBytes = 0;

    onEvent(
      MiniAppSseEvent(
        type: eventType,
        data: payload,
        id: id,
        lastEventId: lastId,
        retryMs: retry,
        origin: origin,
      ),
    );
  }
}

Future<MiniAppStreamingHttpResponse> openStreamingRequest(
  String url, {
  String method = 'GET',
  bool scriptImport = false,
  Map<String, String> headers = const {},
  Uint8List? bodyBytes,
  Duration timeout = const Duration(seconds: 20),
  Duration? idleTimeout,
  int maxRedirects = 5,
  int maxTotalBytes = kMiniAppHttpMaxStreamBytes,
  MiniAppAbortSignal? signal,
  void Function(Uint8List chunk)? onChunk,
  bool treatInitialHostAsExternalForTest = false,
}) async {
  throw UnsupportedError('当前运行环境暂不支持流式 HTTP 请求，请通过宿主网络接口访问。');
}

Future<MiniAppStreamingHttpResponse> fetchStream(
  String url, {
  String method = 'GET',
  bool scriptImport = false,
  Map<String, String> headers = const {},
  Uint8List? bodyBytes,
  Duration timeout = const Duration(seconds: 20),
  Duration? idleTimeout,
  int maxRedirects = 5,
  int maxTotalBytes = kMiniAppHttpMaxStreamBytes,
  MiniAppAbortSignal? signal,
  void Function(Uint8List chunk)? onChunk,
  bool treatInitialHostAsExternalForTest = false,
}) {
  return openStreamingRequest(
    url,
    method: method,
    scriptImport: scriptImport,
    headers: headers,
    bodyBytes: bodyBytes,
    timeout: timeout,
    idleTimeout: idleTimeout,
    maxRedirects: maxRedirects,
    maxTotalBytes: maxTotalBytes,
    signal: signal,
    onChunk: onChunk,
    treatInitialHostAsExternalForTest: treatInitialHostAsExternalForTest,
  );
}

class MiniAppEventSourceHandle {
  static const int connecting = 0;
  static const int open = 1;
  static const int closed = 2;

  MiniAppEventSourceHandle.connect(
    this.url, {
    Map<String, String> headers = const {},
    this.withCredentials = false,
    String? lastEventId,
    Duration connectTimeout = const Duration(seconds: 20),
    Duration? idleTimeout,
    int maxRedirects = 5,
    int maxEventBytes = kMiniAppSseMaxEventBytes,
    int maxTotalBytes = kMiniAppSseMaxStreamBytes,
    MiniAppAbortSignal? signal,
    this.onOpen,
    this.onEvent,
    this.onComment,
    this.onError,
    this.onClose,
    bool treatInitialHostAsExternalForTest = false,
  }) : _lastEventId = lastEventId ?? '' {
    Future<void>.microtask(() {
      onError?.call('当前平台未提供 EventSource (SSE) 传输通道');
      onClose?.call();
    });
  }

  final String url;
  final bool withCredentials;
  final void Function()? onOpen;
  final void Function(MiniAppSseEvent event)? onEvent;
  final void Function(String comment)? onComment;
  final void Function(String error)? onError;
  final void Function()? onClose;
  final String _lastEventId;

  int get readyState => closed;
  String get lastEventId => _lastEventId;
  int? get retryMs => null;
  int get statusCode => 0;
  Map<String, String> get responseHeaders => const <String, String>{};
  Stream<MiniAppSseEvent> get events => const Stream<MiniAppSseEvent>.empty();
  void close() {}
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

/// Pure in-memory virtual sandboxed filesystem (used on Web & headless tests).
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

  Future<void> purgeSandbox() async {
    _files.clear();
    _dirs.clear();
  }

  Future<void> copyFile(String src, String dst) async {
    final bytes = await readAsBytes(src);
    await writeAsBytes(dst, bytes);
  }

  Future<void> moveFile(String src, String dst) async {
    await copyFile(src, dst);
    await remove(src);
  }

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
    return result.toList()..sort();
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

class MiniAppWebSocketHandle {
  MiniAppWebSocketHandle.connect(
    String url, {
    List<String>? protocols,
    this.onOpen,
    this.onMessage,
    this.onError,
    this.onClose,
  }) {
    Future<void>.microtask(() {
      onError?.call('当前平台未提供 WebSocket 传输通道');
      onClose?.call(1006, 'unsupported');
    });
  }

  final void Function()? onOpen;
  final void Function(Object data)? onMessage;
  final void Function(String error)? onError;
  final void Function(int code, String reason)? onClose;

  int get readyState => 3;
  void send(Object data) {}
  void close([int code = 1000, String reason = '']) {}
}

final RegExp _kStubSshHostAllowlist = RegExp(r'^[A-Za-z0-9._:\[\]-]+$');
final RegExp _kStubSshUserAllowlist = RegExp(r'^[A-Za-z0-9._-]+$');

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
      !_kStubSshHostAllowlist.hasMatch(cleanHost)) {
    throw ArgumentError.value(host, 'host', 'SSH host 包含非法字符或前导连字符，已拦截');
  }
  final cleanUser = username.trim();
  if (cleanUser.isEmpty ||
      cleanUser.startsWith('-') ||
      !_kStubSshUserAllowlist.hasMatch(cleanUser)) {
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
  return (ok: false, exitCode: -1, stdout: '', stderr: '当前平台不支持原生 SSH 进程');
}

bool get miniAppSupportsLocalSkillInstall => false;

Map<String, String> miniAppPlatformEnvironment() => const <String, String>{};

Future<({bool ok, String path, String? error})> miniAppInstallLocalSkill({
  required String baseDir,
  required String skillName,
  required String markdown,
}) async {
  return (ok: false, path: '', error: '当前平台不支持写入桌面服务核心本地技能目录');
}

Future<({bool ok, String path, String? error})> miniAppInstallLocalKernelSkill({
  AgentKernelPort? kernel,
  required String skillName,
  required String markdown,
  Map<String, String>? environment,
  String? baseDirOverride,
  String? Function({Map<String, String>? environment})? resolveBaseDir,
}) async {
  return miniAppInstallLocalSkill(
    baseDir: '',
    skillName: skillName,
    markdown: markdown,
  );
}

@Deprecated(
  'Use miniAppInstallLocalKernelSkill with an AgentKernelPort instead.',
)
Future<({bool ok, String path, String? error})> miniAppInstallLocalDshSkill({
  AgentKernelPort? kernel,
  required String skillName,
  required String markdown,
  Map<String, String>? environment,
  String? baseDirOverride,
  String? Function({Map<String, String>? environment})? resolveBaseDir,
}) {
  return miniAppInstallLocalKernelSkill(
    kernel: kernel,
    skillName: skillName,
    markdown: markdown,
    environment: environment,
    baseDirOverride: baseDirOverride,
    resolveBaseDir: resolveBaseDir,
  );
}
