import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import '../kernel/agent_kernel_port.dart';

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
  MiniAppAbortSignal? signal,
  bool treatInitialHostAsExternalForTest = false,
}) async {
  if (signal != null && signal.aborted) {
    throw signal.reason ?? StateError('AbortError: 请求已中止');
  }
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

  JSObject? abortController;
  try {
    final ctor = _window.getProperty<JSFunction?>('AbortController'.toJS);
    if (ctor != null) {
      abortController = ctor.callAsConstructor<JSObject>();
      final jsSignal = abortController.getProperty<JSAny?>('signal'.toJS);
      if (jsSignal != null) {
        init.setProperty('signal'.toJS, jsSignal);
      }
    }
  } catch (_) {}

  final abortCompleter = Completer<Never>();
  abortCompleter.future.ignore();

  void abortBrowserRequest(Object? reason) {
    if (!abortCompleter.isCompleted) {
      abortCompleter.completeError(
        reason ?? StateError('AbortError: 请求已中止'),
      );
    }
    try {
      abortController?.callMethod<JSAny?>('abort'.toJS);
    } catch (_) {}
  }

  Future<T> raceAbort<T>(Future<T> future) {
    if (signal == null) return future;
    if (signal.aborted) {
      return Future<T>.error(signal.reason ?? StateError('AbortError: 请求已中止'));
    }
    return Future.any<T>(<Future<T>>[future, abortCompleter.future]);
  }

  signal?.addListener(abortBrowserRequest);

  try {
    final resp = await raceAbort(
      _window
          .callMethod<JSPromise<JSObject>>('fetch'.toJS, uri.toString().toJS, init)
          .toDart
          .timeout(timeout),
    );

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
          if (signal != null && signal.aborted) {
            throw signal.reason ?? StateError('AbortError: 请求已中止');
          }
          final remaining = timeout - elapsed.elapsed;
          if (remaining <= Duration.zero) throw TimeoutException('下载超时');
          final next = await raceAbort(
            reader.callMethod<JSPromise<JSObject>>('read'.toJS).toDart.timeout(remaining),
          );
          if (next.getProperty<JSBoolean>('done'.toJS).toDart) break;
          final chunk = next.getProperty<JSUint8Array>('value'.toJS).toDart;
          if (output.length + chunk.length > limit) throw StateError('下载超过 16 MiB');
          output.add(chunk);
        }
      } finally {
        try {
          reader.callMethod<JSAny?>('cancel'.toJS);
        } catch (_) {}
      }
      return MiniAppHttpResponse(
        status: status,
        statusText: statusText,
        url: finalUrl,
        headers: respHeaders,
        bodyBytes: output.takeBytes(),
      );
    }
    final buf = await raceAbort(
      resp.callMethod<JSPromise<JSArrayBuffer>>('arrayBuffer'.toJS).toDart.timeout(timeout),
    );
    final bytes = Uint8List.fromList(buf.toDart.asUint8List());
    return MiniAppHttpResponse(
      status: status,
      statusText: statusText,
      url: finalUrl,
      headers: respHeaders,
      bodyBytes: bytes,
    );
  } catch (e) {
    if (signal != null && signal.aborted) {
      throw signal.reason ?? StateError('AbortError: 请求已中止');
    }
    rethrow;
  } finally {
    signal?.removeListener(abortBrowserRequest);
  }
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

/// Progressive chunked HTTP response handle backed by browser `ReadableStream`.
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

class _WebSseStringSink implements Sink<String> {
  _WebSseStringSink(this._onChunk);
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
      StringConversionSink.from(_WebSseStringSink(_onDecodedText)),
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

/// Real browser `window.fetch` + `ReadableStream.getReader()` chunked streaming request.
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
  bool withCredentials = false,
}) async {
  if (signal != null && signal.aborted) {
    throw signal.reason ?? StateError('AbortError: 请求已中止');
  }
  final uri = Uri.tryParse(url.trim());
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    throw ArgumentError('仅支持 http:// 或 https:// 网络请求: $url');
  }
  final hardCap = scriptImport ? 16 * 1024 * 1024 : kMiniAppHttpMaxStreamBytes;
  final effectiveMaxBytes = maxTotalBytes.clamp(1, hardCap);

  final init = JSObject();
  if (scriptImport) {
    init.setProperty('redirect'.toJS, 'error'.toJS);
    init.setProperty('credentials'.toJS, 'omit'.toJS);
    init.setProperty('referrerPolicy'.toJS, 'no-referrer'.toJS);
  } else if (withCredentials) {
    init.setProperty('credentials'.toJS, 'include'.toJS);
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

  JSObject? abortController;
  try {
    final ctor = _window.getProperty<JSFunction?>('AbortController'.toJS);
    if (ctor != null) {
      abortController = ctor.callAsConstructor<JSObject>();
      final jsSignal = abortController.getProperty<JSAny?>('signal'.toJS);
      if (jsSignal != null) {
        init.setProperty('signal'.toJS, jsSignal);
      }
    }
  } catch (_) {}

  void abortBrowserRequest(Object? _) {
    try {
      abortController?.callMethod<JSAny?>('abort'.toJS);
    } catch (_) {}
  }

  signal?.addListener(abortBrowserRequest);

  final JSObject resp;
  try {
    resp = await _window
        .callMethod<JSPromise<JSObject>>('fetch'.toJS, uri.toString().toJS, init)
        .toDart
        .timeout(timeout);
  } catch (e) {
    signal?.removeListener(abortBrowserRequest);
    rethrow;
  }

  final status = (resp.getProperty<JSNumber?>('status'.toJS)?.toDartInt) ?? 200;
  final statusText =
      resp.getProperty<JSAny?>('statusText'.toJS)?.dartify()?.toString() ?? '';
  final finalUrl =
      resp.getProperty<JSAny?>('url'.toJS)?.dartify()?.toString() ?? uri.toString();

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

  final body = resp.getProperty<JSObject?>('body'.toJS);
  final reader = body?.callMethod<JSObject>('getReader'.toJS);
  var closed = false;
  var started = false;
  var totalBytes = 0;

  late final StreamController<Uint8List> controller;
  late final void Function(Object? reason) onStreamAbort;

  Future<void> cleanup({Object? error}) async {
    if (closed) return;
    closed = true;
    signal?.removeListener(abortBrowserRequest);
    signal?.removeListener(onStreamAbort);
    try {
      reader?.callMethod<JSAny?>('cancel'.toJS);
    } catch (_) {}
    abortBrowserRequest(null);
    if (!controller.isClosed) {
      if (error != null && controller.hasListener) {
        controller.addError(error);
      }
      unawaited(controller.close());
    }
  }

  onStreamAbort = (Object? reason) {
    unawaited(cleanup(error: reason ?? StateError('AbortError: 请求已中止')));
  };

  Future<void> pumpReader() async {
    if (started || closed) return;
    started = true;
    if (reader == null) {
      try {
        final buf = await resp
            .callMethod<JSPromise<JSArrayBuffer>>('arrayBuffer'.toJS)
            .toDart
            .timeout(timeout);
        if (!closed) {
          final bytes = Uint8List.fromList(buf.toDart.asUint8List());
          if (bytes.length > effectiveMaxBytes) {
            await cleanup(error: StateError('流式响应体积超过 $effectiveMaxBytes bytes 安全上限'));
            return;
          }
          if (bytes.isNotEmpty) {
            onChunk?.call(bytes);
            if (!controller.isClosed && (onChunk == null || controller.hasListener)) {
              controller.add(bytes);
            }
          }
          await cleanup();
        }
      } catch (err) {
        await cleanup(error: err);
      }
      return;
    }

    try {
      while (!closed) {
        final readFuture =
            reader.callMethod<JSPromise<JSObject>>('read'.toJS).toDart;
        final next = idleTimeout != null
            ? await readFuture.timeout(idleTimeout)
            : await readFuture;
        if (closed) break;
        if (next.getProperty<JSBoolean>('done'.toJS).toDart) {
          await cleanup();
          break;
        }
        final value = next.getProperty<JSUint8Array?>('value'.toJS);
        if (value == null) continue;
        final chunk = Uint8List.fromList(value.toDart);
        if (chunk.isEmpty) continue;
        if (totalBytes + chunk.length > effectiveMaxBytes) {
          await cleanup(error: StateError('流式响应体积超过 $effectiveMaxBytes bytes 安全上限'));
          break;
        }
        totalBytes += chunk.length;
        onChunk?.call(chunk);
        if (!controller.isClosed && (onChunk == null || controller.hasListener)) {
          controller.add(chunk);
        }
      }
    } catch (err) {
      await cleanup(error: err);
    }
  }

  controller = StreamController<Uint8List>(
    onListen: () => unawaited(pumpReader()),
    onCancel: () => cleanup(),
  );

  signal?.addListener(onStreamAbort);
  if (onChunk != null) {
    unawaited(pumpReader());
  }

  return MiniAppStreamingHttpResponse(
    status: status,
    statusText: statusText,
    url: finalUrl,
    headers: respHeaders,
    bodyStream: controller.stream,
    onCancel: () => cleanup(),
    isClosed: () => closed,
  );
}

/// Alias for [openStreamingRequest] matching Fetch streaming semantics.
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

/// Real browser streaming `EventSource` handle supporting custom headers,
/// `withCredentials`, `Last-Event-ID`, standard SSE parsing, and `AbortSignal`.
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
    _externalSignal = signal;
    if (signal != null) {
      if (signal.aborted) {
        _internalSignal.abort(signal.reason);
      } else {
        _externalAbortListener = (Object? _) {
          close();
        };
        signal.addListener(_externalAbortListener!);
      }
    }
    unawaited(
      _start(
        headers: headers,
        connectTimeout: connectTimeout,
        idleTimeout: idleTimeout,
        maxRedirects: maxRedirects,
        maxEventBytes: maxEventBytes,
        maxTotalBytes: maxTotalBytes,
      ),
    );
  }

  final String url;
  final bool withCredentials;
  final void Function()? onOpen;
  final void Function(MiniAppSseEvent event)? onEvent;
  final void Function(String comment)? onComment;
  final void Function(String error)? onError;
  final void Function()? onClose;

  final MiniAppAbortSignal _internalSignal = MiniAppAbortSignal();
  final StreamController<MiniAppSseEvent> _eventController =
      StreamController<MiniAppSseEvent>.broadcast();

  MiniAppAbortSignal? _externalSignal;
  void Function(Object? reason)? _externalAbortListener;
  MiniAppStreamingHttpResponse? _response;
  StreamSubscription<Uint8List>? _bodySub;

  int _readyState = connecting;
  String _lastEventId;
  int? _retryMs;
  int _statusCode = 0;
  Map<String, String> _responseHeaders = const <String, String>{};
  bool _closeNotified = false;

  int get readyState => _readyState;
  String get lastEventId => _lastEventId;
  int? get retryMs => _retryMs;
  int get statusCode => _statusCode;
  Map<String, String> get responseHeaders => _responseHeaders;
  Stream<MiniAppSseEvent> get events => _eventController.stream;

  void _finishClosed() {
    if (_closeNotified) return;
    _closeNotified = true;
    _readyState = closed;
    if (_externalSignal != null && _externalAbortListener != null) {
      _externalSignal!.removeListener(_externalAbortListener!);
      _externalAbortListener = null;
    }
    if (!_eventController.isClosed) {
      unawaited(_eventController.close());
    }
    onClose?.call();
  }

  Future<void> _start({
    required Map<String, String> headers,
    required Duration connectTimeout,
    required Duration? idleTimeout,
    required int maxRedirects,
    required int maxEventBytes,
    required int maxTotalBytes,
  }) async {
    if (_internalSignal.aborted || _readyState == closed) {
      _finishClosed();
      return;
    }
    final reqHeaders = <String, String>{};
    var hasAccept = false;
    var hasCacheControl = false;
    var hasLastEventId = false;
    headers.forEach((k, v) {
      final lower = k.toLowerCase();
      if (lower == 'accept') hasAccept = true;
      if (lower == 'cache-control') hasCacheControl = true;
      if (lower == 'last-event-id') hasLastEventId = true;
      reqHeaders[k] = v;
    });
    if (!hasAccept) reqHeaders['Accept'] = 'text/event-stream';
    if (!hasCacheControl) reqHeaders['Cache-Control'] = 'no-cache';
    if (!hasLastEventId && _lastEventId.isNotEmpty) {
      reqHeaders['Last-Event-ID'] = _lastEventId;
    }

    try {
      final resp = await openStreamingRequest(
        url,
        method: 'GET',
        headers: reqHeaders,
        timeout: connectTimeout,
        idleTimeout: idleTimeout,
        maxRedirects: maxRedirects,
        maxTotalBytes: maxTotalBytes,
        signal: _internalSignal,
        withCredentials: withCredentials,
      );

      if (_internalSignal.aborted || _readyState == closed) {
        await resp.cancel();
        _finishClosed();
        return;
      }

      _response = resp;
      _statusCode = resp.status;
      _responseHeaders = Map<String, String>.unmodifiable(resp.headers);

      if (resp.status == 204) {
        await resp.cancel();
        _finishClosed();
        return;
      }
      if (!resp.ok) {
        await resp.cancel();
        onError?.call('EventSource 连接失败：HTTP ${resp.status} ${resp.statusText}'.trim());
        _finishClosed();
        return;
      }

      final parsedUri = Uri.tryParse(resp.url);
      final origin = parsedUri != null && parsedUri.hasScheme && parsedUri.host.isNotEmpty
          ? '${parsedUri.scheme}://${parsedUri.host}${parsedUri.hasPort ? ':${parsedUri.port}' : ''}'
          : null;

      final parser = MiniAppSseParser(
        origin: origin,
        initialLastEventId: _lastEventId,
        maxEventBytes: maxEventBytes,
        onComment: onComment,
        onRetryChanged: (ms) => _retryMs = ms,
        onEvent: (MiniAppSseEvent event) {
          if (_readyState == closed) return;
          _lastEventId = event.lastEventId;
          if (event.retryMs != null) _retryMs = event.retryMs;
          onEvent?.call(event);
          if (!_eventController.isClosed) {
            _eventController.add(event);
          }
        },
      );

      _readyState = open;
      onOpen?.call();

      _bodySub = resp.bodyStream.listen(
        (Uint8List chunk) {
          if (_readyState == closed) return;
          try {
            parser.addBytes(chunk);
          } catch (err) {
            if (_readyState != closed) {
              onError?.call(err.toString());
              close();
            }
          }
        },
        onError: (Object err) {
          if (_readyState != closed && !_internalSignal.aborted) {
            onError?.call(err.toString());
          }
          close();
        },
        onDone: () {
          try {
            parser.close();
          } catch (_) {}
          _finishClosed();
        },
        cancelOnError: true,
      );
    } catch (err) {
      if (!_internalSignal.aborted && _readyState != closed) {
        onError?.call(err.toString());
      }
      _finishClosed();
    }
  }

  void close() {
    if (_readyState == closed && _closeNotified) return;
    _readyState = closed;
    _internalSignal.abort(StateError('EventSource closed'));
    final sub = _bodySub;
    _bodySub = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((_) {}));
    }
    final resp = _response;
    _response = null;
    if (resp != null) {
      unawaited(resp.cancel().catchError((_) {}));
    }
    _finishClosed();
  }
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

bool get miniAppSupportsLocalSkillInstall => false;

Map<String, String> miniAppPlatformEnvironment() => const <String, String>{};

Future<({bool ok, String path, String? error})> miniAppInstallLocalSkill({
  required String baseDir,
  required String skillName,
  required String markdown,
}) async {
  return (
    ok: false,
    path: '',
    error: 'Web 端由内置 Skill 引擎直接随请求注入，支持任意预设与模型使用',
  );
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
