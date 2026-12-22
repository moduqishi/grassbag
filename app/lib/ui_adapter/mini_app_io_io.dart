import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../kernel/agent_kernel_port.dart';
import 'mini_app_host_policy.dart';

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

const int _kMiniAppHttpMaxBodyBytes = 16 * 1024 * 1024;
const int _kMiniAppHttpMaxRedirectsHardCap = 8;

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

/// Progressive chunked HTTP response handle backed by a live `dart:io` stream.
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
    int maxBytes = _kMiniAppHttpMaxBodyBytes,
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

class _SseStringSink implements Sink<String> {
  _SseStringSink(this._onChunk);
  final void Function(String chunk) _onChunk;

  @override
  void add(String data) {
    if (data.isNotEmpty) _onChunk(data);
  }

  @override
  void close() {}
}

/// Incremental WHATWG-compliant Server-Sent Events (SSE) frame parser.
///
/// Handles chunked UTF-8 multi-byte boundaries, leading BOM stripping, `\r\n` /
/// `\r` / `\n` line endings, multi-line `data:` concatenation, custom `event:`,
/// `id:`, `retry:`, comment lines (`:...`), and strict single-frame byte caps.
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
      StringConversionSink.from(_SseStringSink(_onDecodedText)),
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
        // Unknown SSE fields are ignored per WHATWG EventSource specification.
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

String _normalizeSlashes(String p) => p.replaceAll('\\', '/');

String _stripTrailingSlash(String p) {
  var result = p;
  while (result.length > 1 && result.endsWith('/')) {
    if (result.length == 3 && result[1] == ':') break;
    result = result.substring(0, result.length - 1);
  }
  return result;
}

bool _isAbsoluteFsPath(String p) {
  if (p.startsWith('/') || p.startsWith(r'\\')) return true;
  return RegExp(r'^[A-Za-z]:[\\/]').hasMatch(p);
}

bool _isWithinCanonicalRoot(String candidate, String canonicalRoot) {
  final normRoot = _stripTrailingSlash(_normalizeSlashes(canonicalRoot));
  final normCandidate = _stripTrailingSlash(_normalizeSlashes(candidate));
  if (Platform.isWindows) {
    final lr = normRoot.toLowerCase();
    final lc = normCandidate.toLowerCase();
    return lc == lr || lc.startsWith('$lr/');
  }
  return normCandidate == normRoot || normCandidate.startsWith('$normRoot/');
}

String _lexicalNormalizePosix(String p) {
  final isAbs = p.startsWith('/');
  final parts = <String>[];
  for (final seg in p.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (parts.isNotEmpty) {
        parts.removeLast();
      }
    } else {
      parts.add(seg);
    }
  }
  final joined = parts.join('/');
  return isAbs ? '/$joined' : joined;
}

/// Resolves [rawPath] strictly inside [sandboxRoot] (existing regular file only),
/// following symlinks for both the file and its parent directory to prevent escape.
/// Returns the canonical path if safe, or `null` otherwise.
String? _resolveExistingFileInsideSandboxSync(String rawPath, String sandboxRoot) {
  final cleanPath = rawPath.trim();
  final cleanRoot = sandboxRoot.trim();
  if (cleanPath.isEmpty ||
      cleanRoot.isEmpty ||
      cleanPath.contains('\u0000') ||
      cleanRoot.contains('\u0000')) {
    return null;
  }
  try {
    final rootDir = Directory(cleanRoot);
    if (!rootDir.existsSync()) return null;
    final canonicalRoot = _stripTrailingSlash(_normalizeSlashes(rootDir.resolveSymbolicLinksSync()));

    final candidatePath = _isAbsoluteFsPath(cleanPath)
        ? cleanPath
        : '$canonicalRoot/${_normalizeSlashes(cleanPath)}';

    final f = File(candidatePath);
    if (!f.existsSync()) return null;

    final canonicalTarget = _stripTrailingSlash(_normalizeSlashes(f.resolveSymbolicLinksSync()));
    final canonicalParent = _stripTrailingSlash(_normalizeSlashes(f.parent.resolveSymbolicLinksSync()));

    if (!_isWithinCanonicalRoot(canonicalTarget, canonicalRoot) ||
        !_isWithinCanonicalRoot(canonicalParent, canonicalRoot)) {
      return null;
    }
    if (FileSystemEntity.typeSync(canonicalTarget, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    return canonicalTarget;
  } catch (_) {
    return null;
  }
}

/// Returns `true` if [addr] is a link-local address (`169.254.0.0/16`, `fe80::/10`,
/// or IPv4-mapped / IPv4-compatible / NAT64 IPv6 embedding `169.254.x.x`).
bool isMiniAppLinkLocalAddress(InternetAddress addr) {
  final raw = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4 && raw.length == 4) {
    return isMiniAppLinkLocalIpv4Bytes(raw);
  }
  if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
    if (addr.isLinkLocal) return true;
    return isMiniAppLinkLocalIpv6Bytes(raw);
  }
  return false;
}

/// Returns `true` if [addr] is a loopback address (`127.0.0.0/8`, `::1`,
/// or IPv4-mapped / IPv4-compatible / NAT64 IPv6 loopback).
bool isMiniAppLoopbackAddress(InternetAddress addr) {
  if (addr.isLoopback) return true;
  final raw = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4 && raw.length == 4) {
    return isMiniAppLoopbackIpv4Bytes(raw);
  }
  if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
    return isMiniAppLoopbackIpv6Bytes(raw);
  }
  return false;
}

/// Returns `true` if [addr] is loopback (`127.0.0.0/8`, `::1`, `0.0.0.0/8`, `::`)
/// or link-local (`169.254.0.0/16`, `fe80::/10`), including IPv4-mapped,
/// IPv4-compatible, and NAT64 IPv6 forms.
bool isMiniAppLoopbackOrLinkLocalAddress(InternetAddress addr) {
  if (isMiniAppLinkLocalAddress(addr) || isMiniAppLoopbackAddress(addr)) {
    return true;
  }
  return isMiniAppLoopbackOrLinkLocalIpBytes(addr.rawAddress);
}

/// Returns `true` if [rawHost] syntactically identifies a link-local or cloud
/// metadata address (including legacy IPv4, IPv4-mapped/IPv4-compatible/NAT64
/// IPv6, `metadata.google.internal`, `metadata.goog`, `*.local`, and malformed
/// IPv6 fail-closed).
bool isMiniAppLinkLocalHost(String rawHost) {
  return isMiniAppCloudMetadataOrLinkLocalHost(rawHost);
}

/// Returns `true` if [rawHost] syntactically identifies a loopback host
/// (`localhost`, `*.localhost`, `ip6-localhost`, `ip6-loopback`, `127.0.0.0/8`,
/// `::1`, legacy IPv4 loopback forms, or IPv4-mapped/IPv4-compatible/NAT64 IPv6
/// loopback).
bool isMiniAppLoopbackHost(String rawHost) {
  return isMiniAppLoopbackHostPolicy(rawHost);
}

/// Returns `true` if [rawHost] syntactically identifies localhost, loopback,
/// unspecified (`0.0.0.0`/`::`), link-local (`169.254.0.0/16`/`fe80::/10`/`*.local`),
/// cloud metadata (`metadata.google.internal`/`metadata.goog`), or malformed IPv6
/// (fail-closed).
bool isMiniAppLoopbackOrLinkLocalHost(String rawHost) {
  return isMiniAppRestrictedHost(rawHost, treatEmptyAsRestricted: false);
}

/// Resolves the proxy policy for mini-app HTTP/WebSocket [uri]:
/// - Always returns `'DIRECT'` for loopback hosts (`127.0.0.0/8`, `localhost`,
///   `*.localhost`, `::1`, and IPv4-mapped IPv6 loopback forms such as
///   `::ffff:127.0.0.1` / `::ffff:7f00:1`) so system/VPN proxies cannot hijack
///   local loopback requests or receive local credentials.
/// - Falls back to [HttpClient.findProxyFromEnvironment] for non-loopback hosts.
String resolveMiniAppProxyForUri(
  Uri uri, {
  Map<String, String>? environment,
}) {
  if (isMiniAppLoopbackHost(uri.host)) {
    return 'DIRECT';
  }
  return HttpClient.findProxyFromEnvironment(uri, environment: environment);
}

/// Asynchronous DNS host resolver signature (defaults to [InternetAddress.lookup],
/// injectable in tests for deterministic offline SSRF / fail-closed verification).
typedef MiniAppHostResolver = Future<List<InternetAddress>> Function(String host);

/// Pure SSRF guard for initial HTTP/WebSocket targets:
/// - Always blocks link-local / cloud metadata addresses (`169.254.0.0/16`, `fe80::/10`,
///   `::ffff:169.254.x.x`) both syntactically and after DNS resolution.
/// - When [blockLoopback] is `true` (e.g. remote script imports), also blocks
///   `localhost`, loopback (`127.0.0.0/8`, `::1`), and unspecified (`0.0.0.0/8`, `::`).
void validateMiniAppInitialTarget({
  required Uri targetUri,
  bool blockLoopback = false,
  Iterable<InternetAddress>? resolvedTargetAddresses,
  String targetLabel = '网络请求',
}) {
  if (targetUri.host.trim().isEmpty) {
    throw StateError('安全策略拦截：$targetLabel目标缺少主机名');
  }
  if (isMiniAppLinkLocalHost(targetUri.host)) {
    throw StateError('安全策略拦截：禁止$targetLabel访问链路本地/元数据地址 (${targetUri.host})');
  }
  if (blockLoopback && isMiniAppLoopbackOrLinkLocalHost(targetUri.host)) {
    throw StateError('安全策略拦截：禁止$targetLabel访问本机回环或链路本地地址 (${targetUri.host})');
  }

  if (resolvedTargetAddresses != null) {
    if (resolvedTargetAddresses.isEmpty) {
      throw StateError(
        '安全策略拦截：$targetLabel目标域名 DNS 解析结果为空，已按 fail-closed 策略拒绝 (${targetUri.host})',
      );
    }
    for (final addr in resolvedTargetAddresses) {
      if (isMiniAppLinkLocalAddress(addr)) {
        throw StateError(
          '安全策略拦截：$targetLabel目标域名解析至链路本地/元数据地址 (${targetUri.host} -> ${addr.address})',
        );
      }
      if (blockLoopback && isMiniAppLoopbackOrLinkLocalAddress(addr)) {
        throw StateError(
          '安全策略拦截：$targetLabel目标域名解析至本机回环地址 (${targetUri.host} -> ${addr.address})',
        );
      }
    }
  }
}

/// Resolves non-literal domain names and validates the resulting IP addresses
/// fail-closed: any DNS lookup failure or empty result rejects the request.
///
/// Returns the validated, unmodifiable list of [InternetAddress] targets (or
/// the parsed literal [InternetAddress] for IP literals) so callers can pin
/// subsequent TCP/TLS sockets via [HttpClient.connectionFactory] without
/// triggering a second DNS resolution (TOCTOU DNS rebinding protection).
Future<List<InternetAddress>> _validateMiniAppHostWithDnsFailClosed({
  required Uri targetUri,
  required void Function(List<InternetAddress> resolved) validateResolved,
  required Duration Function() remainingBudget,
  required String targetLabel,
  MiniAppHostResolver? hostResolver,
}) async {
  final normHost = normalizeMiniAppHostLiteral(targetUri.host);
  if (normHost.isEmpty) {
    throw StateError('安全策略拦截：$targetLabel目标缺少主机名');
  }
  // IP literals are already checked syntactically; return the parsed address
  // directly so no DNS lookup is needed.
  final parsedLiteral = tryParseMiniAppIpLiteral(targetUri.host);
  if (parsedLiteral != null) {
    return List<InternetAddress>.unmodifiable(<InternetAddress>[
      InternetAddress.fromRawAddress(
        parsedLiteral.bytes,
        type: parsedLiteral.isIpv6
            ? InternetAddressType.IPv6
            : InternetAddressType.IPv4,
      ),
    ]);
  }
  final parsedAddress = InternetAddress.tryParse(normHost);
  if (parsedAddress != null) {
    return List<InternetAddress>.unmodifiable(<InternetAddress>[parsedAddress]);
  }

  final resolver = hostResolver ?? InternetAddress.lookup;
  final List<InternetAddress> resolved;
  try {
    resolved = await resolver(normHost).timeout(remainingBudget());
  } on TimeoutException {
    rethrow;
  } catch (e) {
    throw StateError(
      '安全策略拦截：$targetLabel目标主机 DNS 解析失败，已按 fail-closed 策略拒绝 (${targetUri.host}: $e)',
    );
  }
  if (resolved.isEmpty) {
    throw StateError(
      '安全策略拦截：$targetLabel目标主机 DNS 解析结果为空，已按 fail-closed 策略拒绝 (${targetUri.host})',
    );
  }
  validateResolved(resolved);
  return List<InternetAddress>.unmodifiable(resolved);
}

typedef MiniAppPinnedSocketConnector = Future<ConnectionTask<Socket>> Function(
  InternetAddress address,
  int port,
);

typedef MiniAppProxySocketConnector = Future<ConnectionTask<Socket>> Function(
  String proxyHost,
  int proxyPort,
);

typedef MiniAppPinnedTlsUpgrader = Future<Socket> Function(
  Socket socket, {
  required String host,
});

typedef MiniAppHttpConnectionFactory = Future<ConnectionTask<Socket>> Function(
  Uri url,
  String? proxyHost,
  int? proxyPort,
);

/// Builds a `dart:io` [HttpClient.connectionFactory] that pins direct TCP/TLS
/// connections to the pre-validated [InternetAddress] list in [pinnedHosts]
/// (keyed by [normalizeMiniAppHostLiteral]), preventing TOCTOU DNS rebinding
/// between SSRF validation and socket connection.
///
/// - When a system proxy is active ([proxyHost] and [proxyPort] are non-null),
///   connects to `(proxyHost, proxyPort)` so `HttpClient` can perform standard
///   HTTP proxy forwarding or `CONNECT` tunneling.
/// - For direct connections (`proxyHost == null`), connects exclusively to the
///   pre-validated [InternetAddress] entries in [pinnedHosts] without triggering
///   OS DNS resolution; unpinned hosts fail closed with [SocketException].
/// - For `https` / `wss` targets, upgrades the pinned TCP socket via
///   [SecureSocket.secure] using the original `uri.host` to preserve TLS SNI
///   and certificate hostname verification.
MiniAppHttpConnectionFactory createMiniAppPinnedConnectionFactory({
  required Map<String, List<InternetAddress>> pinnedHosts,
  MiniAppPinnedSocketConnector? socketConnector,
  MiniAppProxySocketConnector? proxySocketConnector,
  MiniAppPinnedTlsUpgrader? tlsUpgrader,
}) {
  final connectPinned = socketConnector ??
      (InternetAddress address, int port) => Socket.startConnect(address, port);
  final connectProxy = proxySocketConnector ??
      (String host, int port) => Socket.startConnect(host, port);
  final upgradeTls = tlsUpgrader ??
      (Socket socket, {required String host}) =>
          SecureSocket.secure(socket, host: host);

  return (Uri uri, String? proxyHost, int? proxyPort) async {
    if (proxyHost != null && proxyHost.isNotEmpty && proxyPort != null) {
      return connectProxy(proxyHost, proxyPort);
    }

    final normHost = normalizeMiniAppHostLiteral(uri.host);
    final addresses = pinnedHosts[normHost];
    if (addresses == null || addresses.isEmpty) {
      throw SocketException(
        '安全策略拦截：拒绝连接未通过 DNS 校验钉定的主机 (${uri.host})',
      );
    }

    final scheme = uri.scheme.toLowerCase();
    final isSecure = scheme == 'https' || scheme == 'wss';
    final port =
        (uri.hasPort && uri.port > 0) ? uri.port : (isSecure ? 443 : 80);

    // Fast path: single pinned IP for plain TCP (http / ws).
    if (!isSecure && addresses.length == 1) {
      return connectPinned(addresses.first, port);
    }

    final completer = Completer<Socket>();
    var cancelled = false;
    ConnectionTask<Socket>? activeTask;
    Socket? activeRawSocket;

    void cancel() {
      if (cancelled) return;
      cancelled = true;
      try {
        activeTask?.cancel();
      } catch (_) {}
      activeTask = null;
      final sock = activeRawSocket;
      activeRawSocket = null;
      if (sock != null) {
        try {
          sock.destroy();
        } catch (_) {}
      }
      if (!completer.isCompleted) {
        completer.completeError(
          SocketException(
            'Connection attempt cancelled, host: ${uri.host}, port: $port',
          ),
        );
      }
    }

    Future<void> connectSequential() async {
      Object? lastError;
      StackTrace? lastStackTrace;
      for (final addr in addresses) {
        if (cancelled) return;
        Socket? rawSocket;
        try {
          final task = await connectPinned(addr, port);
          if (cancelled) {
            try {
              task.cancel();
            } catch (_) {}
            return;
          }
          activeTask = task;
          rawSocket = await task.socket;
          activeTask = null;
          if (cancelled) {
            try {
              rawSocket.destroy();
            } catch (_) {}
            return;
          }
          if (!isSecure) {
            if (!completer.isCompleted) {
              completer.complete(rawSocket);
            } else {
              try {
                rawSocket.destroy();
              } catch (_) {}
            }
            return;
          }
          activeRawSocket = rawSocket;
          final secureSocket = await upgradeTls(rawSocket, host: uri.host);
          activeRawSocket = null;
          if (cancelled) {
            try {
              secureSocket.destroy();
            } catch (_) {}
            return;
          }
          if (!completer.isCompleted) {
            completer.complete(secureSocket);
          } else {
            try {
              secureSocket.destroy();
            } catch (_) {}
          }
          return;
        } catch (err, st) {
          activeTask = null;
          if (activeRawSocket != null) {
            try {
              activeRawSocket!.destroy();
            } catch (_) {}
            activeRawSocket = null;
          } else if (rawSocket != null) {
            try {
              rawSocket.destroy();
            } catch (_) {}
          }
          if (cancelled) return;
          // TLS/certificate handshake errors must fail immediately rather than
          // silently falling back to another IP.
          if (err is HandshakeException || err is TlsException) {
            if (!completer.isCompleted) {
              completer.completeError(err, st);
            }
            return;
          }
          lastError = err;
          lastStackTrace = st;
        }
      }
      if (!completer.isCompleted) {
        completer.completeError(
          lastError ??
              SocketException(
                'Failed to connect to pinned host: ${uri.host}',
                address: addresses.first,
                port: port,
              ),
          lastStackTrace,
        );
      }
    }

    unawaited(connectSequential());
    return ConnectionTask.fromSocket<Socket>(completer.future, cancel);
  };
}

HttpClient _createPinnedMiniAppHttpClient(
  Map<String, List<InternetAddress>> pinnedHosts,
) {
  final client = HttpClient()..findProxy = resolveMiniAppProxyForUri;
  final factory = createMiniAppPinnedConnectionFactory(
    pinnedHosts: pinnedHosts,
  );
  try {
    client.connectionFactory = factory;
  } on NoSuchMethodError {
    // Allow partial HttpClient test doubles installed via HttpOverrides that
    // omit `set connectionFactory`. In production (HttpOverrides.current == null),
    // real dart:io HttpClient always supports `connectionFactory` — fail closed.
    if (HttpOverrides.current == null) {
      rethrow;
    }
  }
  return client;
}

/// Pure SSRF redirect guard: blocks external hosts from redirecting to loopback
/// or link-local targets (syntactically or via resolved DNS [resolvedTargetAddresses]),
/// and always blocks redirects to link-local/metadata addresses.
void validateMiniAppHttpRedirectTarget({
  required Uri initialUri,
  required Uri targetUri,
  Iterable<InternetAddress>? resolvedTargetAddresses,
  bool treatInitialHostAsExternalForTest = false,
}) {
  if (targetUri.scheme != 'http' && targetUri.scheme != 'https') {
    throw StateError('安全策略拦截：HTTP 重定向目标仅允许 http:// 或 https:// (${targetUri.scheme})');
  }
  if (targetUri.host.trim().isEmpty) {
    throw StateError('安全策略拦截：HTTP 重定向目标缺少主机名');
  }

  final initialIsLocal = !treatInitialHostAsExternalForTest &&
      !isMiniAppMalformedIpv6Host(initialUri.host) &&
      isMiniAppLoopbackOrLinkLocalHost(initialUri.host);

  if (isMiniAppLinkLocalHost(targetUri.host)) {
    throw StateError('安全策略拦截：禁止重定向至链路本地/元数据地址 (${targetUri.host})');
  }
  if (!initialIsLocal && isMiniAppLoopbackOrLinkLocalHost(targetUri.host)) {
    throw StateError('安全策略拦截：禁止将外部 HTTP 请求重定向至本机回环或链路本地地址 (${targetUri.host})');
  }

  if (resolvedTargetAddresses != null) {
    if (resolvedTargetAddresses.isEmpty) {
      throw StateError(
        '安全策略拦截：重定向目标域名 DNS 解析结果为空，已按 fail-closed 策略拒绝 (${targetUri.host})',
      );
    }
    for (final addr in resolvedTargetAddresses) {
      if (isMiniAppLinkLocalAddress(addr)) {
        throw StateError(
          '安全策略拦截：重定向目标域名解析至链路本地/元数据地址 (${targetUri.host} -> ${addr.address})',
        );
      }
      if (!initialIsLocal && isMiniAppLoopbackOrLinkLocalAddress(addr)) {
        throw StateError(
          '安全策略拦截：外部请求重定向目标域名解析至本机回环地址 (${targetUri.host} -> ${addr.address})',
        );
      }
    }
  }
}

bool _isSameOrigin(Uri a, Uri b) {
  int effectivePort(Uri u) => u.hasPort ? u.port : (u.scheme == 'https' ? 443 : 80);
  return a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
      a.host.toLowerCase() == b.host.toLowerCase() &&
      effectivePort(a) == effectivePort(b);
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
  MiniAppHostResolver? hostResolver,
  HttpClient Function()? httpClientFactory,
}) async {
  Object abortReason() => signal?.reason ?? StateError('AbortError: 请求已中止');
  if (signal != null && signal.aborted) {
    throw abortReason();
  }
  final initialUri = Uri.tryParse(url.trim());
  if (initialUri == null ||
      (initialUri.scheme != 'http' && initialUri.scheme != 'https') ||
      initialUri.host.trim().isEmpty) {
    throw ArgumentError('仅支持 http:// 或 https:// 网络请求: $url');
  }
  final effectiveMaxRedirects = maxRedirects.clamp(0, _kMiniAppHttpMaxRedirectsHardCap);
  final stopwatch = Stopwatch()..start();

  final abortCompleter = Completer<Never>();
  abortCompleter.future.ignore();
  HttpClient? client;
  HttpClientRequest? activeReq;
  StreamIterator<List<int>>? activeIterator;

  void onAbort(Object? reason) {
    final err = reason ?? StateError('AbortError: 请求已中止');
    if (!abortCompleter.isCompleted) {
      abortCompleter.completeError(err);
    }
    try {
      activeReq?.abort(err);
    } catch (_) {}
    final iter = activeIterator;
    if (iter != null) {
      unawaited(iter.cancel().catchError((_) {}));
    }
    try {
      client?.close(force: true);
    } catch (_) {}
  }

  Future<T> raceAbort<T>(Future<T> future) {
    if (signal == null) return future;
    if (signal.aborted) {
      return Future<T>.error(abortReason());
    }
    // Swallow late errors from the losing future when abort wins.
    future.ignore();
    return Future.any<T>(<Future<T>>[future, abortCompleter.future]);
  }

  Duration remainingBudget() {
    if (signal != null && signal.aborted) {
      throw abortReason();
    }
    final left = timeout - stopwatch.elapsed;
    if (left <= Duration.zero) {
      throw TimeoutException('HTTP 请求超过总超时时间 (${timeout.inMilliseconds}ms)', timeout);
    }
    return left;
  }

  signal?.addListener(onAbort);
  try {
    final initialLabel = scriptImport ? '远程脚本导入' : 'HTTP 请求';
    // Syntactic SSRF check on initial target (always blocks link-local/metadata;
    // also blocks loopback/localhost for remote script imports).
    validateMiniAppInitialTarget(
      targetUri: initialUri,
      blockLoopback: scriptImport,
      targetLabel: initialLabel,
    );
    // DNS-level SSRF check (fail-closed) on initial target before opening socket.
    final initialPinnedAddresses = await raceAbort(
      _validateMiniAppHostWithDnsFailClosed(
        targetUri: initialUri,
        remainingBudget: remainingBudget,
        targetLabel: initialLabel,
        hostResolver: hostResolver,
        validateResolved: (resolved) {
          validateMiniAppInitialTarget(
            targetUri: initialUri,
            blockLoopback: scriptImport,
            resolvedTargetAddresses: resolved,
            targetLabel: initialLabel,
          );
        },
      ),
    );
    if (signal != null && signal.aborted) {
      throw abortReason();
    }

    final pinnedHosts = <String, List<InternetAddress>>{
      normalizeMiniAppHostLiteral(initialUri.host): initialPinnedAddresses,
    };
    final httpClient = httpClientFactory != null
        ? httpClientFactory()
        : _createPinnedMiniAppHttpClient(pinnedHosts);
    client = httpClient;
    httpClient.connectionTimeout = timeout;

    var currentUri = initialUri;
    var currentMethod = method.toUpperCase();
    var currentBody = bodyBytes;
    var currentHeaders = Map<String, String>.from(headers);
    var redirectCount = 0;

    while (true) {
      httpClient.connectionTimeout = remainingBudget();
      final req = await raceAbort(
        httpClient.openUrl(currentMethod, currentUri).timeout(remainingBudget()),
      );
      activeReq = req;
      if (signal != null && signal.aborted) {
        try {
          req.abort(abortReason());
        } catch (_) {}
        throw abortReason();
      }
      req.followRedirects = false;
      currentHeaders.forEach((k, v) {
        req.headers.set(k, v);
      });
      if (currentBody != null &&
          currentBody.isNotEmpty &&
          currentMethod != 'GET' &&
          currentMethod != 'HEAD') {
        req.contentLength = currentBody.length;
        req.add(currentBody);
      }
      final resp = await raceAbort(req.close().timeout(remainingBudget()));
      activeReq = null;

      final isRedirectStatus = resp.statusCode == 301 ||
          resp.statusCode == 302 ||
          resp.statusCode == 303 ||
          resp.statusCode == 307 ||
          resp.statusCode == 308;
      final location = resp.headers.value(HttpHeaders.locationHeader);

      if (!scriptImport && isRedirectStatus && location != null && location.trim().isNotEmpty) {
        try {
          await raceAbort(resp.drain<void>().timeout(remainingBudget()));
        } catch (_) {
          if (signal != null && signal.aborted) rethrow;
        }
        redirectCount++;
        if (redirectCount > effectiveMaxRedirects) {
          throw StateError('HTTP 重定向次数超过安全上限 ($effectiveMaxRedirects 次)');
        }
        final nextUri = currentUri.resolve(location.trim());

        // Syntactic SSRF check first (fast path, no DNS needed for IP literals / localhost)
        validateMiniAppHttpRedirectTarget(
          initialUri: initialUri,
          targetUri: nextUri,
          treatInitialHostAsExternalForTest: treatInitialHostAsExternalForTest,
        );

        // DNS-level SSRF check (fail-closed) for domain names to block DNS-rebinding/localtest redirects
        final nextPinnedAddresses = await raceAbort(
          _validateMiniAppHostWithDnsFailClosed(
            targetUri: nextUri,
            remainingBudget: remainingBudget,
            targetLabel: 'HTTP 重定向',
            hostResolver: hostResolver,
            validateResolved: (resolved) {
              validateMiniAppHttpRedirectTarget(
                initialUri: initialUri,
                targetUri: nextUri,
                resolvedTargetAddresses: resolved,
                treatInitialHostAsExternalForTest: treatInitialHostAsExternalForTest,
              );
            },
          ),
        );
        pinnedHosts[normalizeMiniAppHostLiteral(nextUri.host)] =
            nextPinnedAddresses;

        if (!_isSameOrigin(currentUri, nextUri)) {
          currentHeaders.removeWhere((k, _) {
            final lower = k.toLowerCase();
            return lower == 'authorization' ||
                lower == 'cookie' ||
                lower == 'proxy-authorization';
          });
        }

        if (resp.statusCode == 303 ||
            ((resp.statusCode == 301 || resp.statusCode == 302) && currentMethod == 'POST')) {
          currentMethod = 'GET';
          currentBody = null;
          currentHeaders.removeWhere((k, _) {
            final lower = k.toLowerCase();
            return lower == 'content-length' || lower == 'content-type';
          });
        }

        currentUri = nextUri;
        continue;
      }

      final bodyBuilder = BytesBuilder(copy: false);
      final iterator = StreamIterator<List<int>>(resp);
      activeIterator = iterator;
      try {
        while (await raceAbort(iterator.moveNext().timeout(remainingBudget()))) {
          final part = iterator.current;
          if (bodyBuilder.length + part.length > _kMiniAppHttpMaxBodyBytes) {
            throw StateError('响应体积超过 16 MB 安全上限');
          }
          bodyBuilder.add(part);
        }
      } finally {
        activeIterator = null;
        unawaited(iterator.cancel().catchError((_) {}));
      }

      if (signal != null && signal.aborted) {
        throw abortReason();
      }

      final respHeaders = <String, String>{};
      resp.headers.forEach((name, values) {
        respHeaders[name.toLowerCase()] = values.join(', ');
      });
      return MiniAppHttpResponse(
        status: resp.statusCode,
        statusText: resp.reasonPhrase,
        url: currentUri.toString(),
        headers: respHeaders,
        bodyBytes: bodyBuilder.takeBytes(),
      );
    }
  } catch (e) {
    if (signal != null && signal.aborted) {
      throw abortReason();
    }
    rethrow;
  } finally {
    signal?.removeListener(onAbort);
    try {
      client?.close(force: true);
    } catch (_) {}
  }
}

/// Opens a true chunked streaming HTTP request reusing all SSRF/DNS fail-closed
/// checks, loopback direct proxy bypass, manual redirect validation, cross-origin
/// credential stripping, and total stream byte caps.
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
  MiniAppHostResolver? hostResolver,
  HttpClient Function()? httpClientFactory,
}) async {
  if (signal != null && signal.aborted) {
    throw signal.reason ?? StateError('AbortError: 请求已中止');
  }
  final initialUri = Uri.tryParse(url.trim());
  if (initialUri == null ||
      (initialUri.scheme != 'http' && initialUri.scheme != 'https') ||
      initialUri.host.trim().isEmpty) {
    throw ArgumentError('仅支持 http:// 或 https:// 网络请求: $url');
  }

  final effectiveMaxRedirects =
      maxRedirects.clamp(0, _kMiniAppHttpMaxRedirectsHardCap);
  final hardCap =
      scriptImport ? _kMiniAppHttpMaxBodyBytes : kMiniAppHttpMaxStreamBytes;
  final effectiveMaxBytes = maxTotalBytes.clamp(1, hardCap);
  final stopwatch = Stopwatch()..start();

  Duration remainingBudget() {
    if (signal != null && signal.aborted) {
      throw signal.reason ?? StateError('AbortError: 请求已中止');
    }
    final left = timeout - stopwatch.elapsed;
    if (left <= Duration.zero) {
      throw TimeoutException(
        'HTTP 流式请求连接超过总超时时间 (${timeout.inMilliseconds}ms)',
        timeout,
      );
    }
    return left;
  }

  final initialLabel = scriptImport ? '远程脚本导入' : 'HTTP 流式请求';
  validateMiniAppInitialTarget(
    targetUri: initialUri,
    blockLoopback: scriptImport,
    targetLabel: initialLabel,
  );
  final initialPinnedAddresses = await _validateMiniAppHostWithDnsFailClosed(
    targetUri: initialUri,
    remainingBudget: remainingBudget,
    targetLabel: initialLabel,
    hostResolver: hostResolver,
    validateResolved: (resolved) {
      validateMiniAppInitialTarget(
        targetUri: initialUri,
        blockLoopback: scriptImport,
        resolvedTargetAddresses: resolved,
        targetLabel: initialLabel,
      );
    },
  );
  if (signal != null && signal.aborted) {
    throw signal.reason ?? StateError('AbortError: 请求已中止');
  }

  final pinnedHosts = <String, List<InternetAddress>>{
    normalizeMiniAppHostLiteral(initialUri.host): initialPinnedAddresses,
  };
  final client = httpClientFactory != null
      ? httpClientFactory()
      : _createPinnedMiniAppHttpClient(pinnedHosts);
  client.connectionTimeout = timeout;

  void onHandshakeAbort(Object? _) {
    try {
      client.close(force: true);
    } catch (_) {}
  }

  signal?.addListener(onHandshakeAbort);
  var handoffSucceeded = false;

  try {
    var currentUri = initialUri;
    var currentMethod = method.toUpperCase();
    var currentBody = bodyBytes;
    var currentHeaders = Map<String, String>.from(headers);
    var redirectCount = 0;

    while (true) {
      client.connectionTimeout = remainingBudget();
      final req = await client
          .openUrl(currentMethod, currentUri)
          .timeout(remainingBudget());
      req.followRedirects = false;
      currentHeaders.forEach((k, v) {
        req.headers.set(k, v);
      });
      if (currentBody != null &&
          currentBody.isNotEmpty &&
          currentMethod != 'GET' &&
          currentMethod != 'HEAD') {
        req.contentLength = currentBody.length;
        req.add(currentBody);
      }
      final resp = await req.close().timeout(remainingBudget());

      final isRedirectStatus = resp.statusCode == 301 ||
          resp.statusCode == 302 ||
          resp.statusCode == 303 ||
          resp.statusCode == 307 ||
          resp.statusCode == 308;
      final location = resp.headers.value(HttpHeaders.locationHeader);

      if (!scriptImport &&
          isRedirectStatus &&
          location != null &&
          location.trim().isNotEmpty) {
        try {
          await resp.drain<void>().timeout(remainingBudget());
        } catch (_) {}
        redirectCount++;
        if (redirectCount > effectiveMaxRedirects) {
          throw StateError('HTTP 重定向次数超过安全上限 ($effectiveMaxRedirects 次)');
        }
        final nextUri = currentUri.resolve(location.trim());

        validateMiniAppHttpRedirectTarget(
          initialUri: initialUri,
          targetUri: nextUri,
          treatInitialHostAsExternalForTest: treatInitialHostAsExternalForTest,
        );
        final nextPinnedAddresses = await _validateMiniAppHostWithDnsFailClosed(
          targetUri: nextUri,
          remainingBudget: remainingBudget,
          targetLabel: 'HTTP 重定向',
          hostResolver: hostResolver,
          validateResolved: (resolved) {
            validateMiniAppHttpRedirectTarget(
              initialUri: initialUri,
              targetUri: nextUri,
              resolvedTargetAddresses: resolved,
              treatInitialHostAsExternalForTest:
                  treatInitialHostAsExternalForTest,
            );
          },
        );
        pinnedHosts[normalizeMiniAppHostLiteral(nextUri.host)] =
            nextPinnedAddresses;

        if (!_isSameOrigin(currentUri, nextUri)) {
          currentHeaders.removeWhere((k, _) {
            final lower = k.toLowerCase();
            return lower == 'authorization' ||
                lower == 'cookie' ||
                lower == 'proxy-authorization';
          });
        }
        if (resp.statusCode == 303 ||
            ((resp.statusCode == 301 || resp.statusCode == 302) &&
                currentMethod == 'POST')) {
          currentMethod = 'GET';
          currentBody = null;
          currentHeaders.removeWhere((k, _) {
            final lower = k.toLowerCase();
            return lower == 'content-length' || lower == 'content-type';
          });
        }
        currentUri = nextUri;
        continue;
      }

      if (signal != null && signal.aborted) {
        try {
          await resp.drain<void>().timeout(const Duration(milliseconds: 200));
        } catch (_) {}
        throw signal.reason ?? StateError('AbortError: 请求已中止');
      }

      final respHeaders = <String, String>{};
      resp.headers.forEach((name, values) {
        respHeaders[name.toLowerCase()] = values.join(', ');
      });

      signal?.removeListener(onHandshakeAbort);

      StreamSubscription<List<int>>? respSub;
      Timer? idleTimer;
      var closed = false;
      var started = false;
      var totalBytes = 0;

      late final StreamController<Uint8List> controller;
      late final void Function(Object? reason) onStreamAbort;

      Future<void> cleanup({Object? error}) async {
        if (closed) return;
        closed = true;
        idleTimer?.cancel();
        idleTimer = null;
        signal?.removeListener(onStreamAbort);
        try {
          client.close(force: true);
        } catch (_) {}
        final sub = respSub;
        respSub = null;
        if (sub != null) {
          try {
            await sub.cancel();
          } catch (_) {}
        }
        if (!controller.isClosed) {
          if (error != null && controller.hasListener) {
            controller.addError(error);
          }
          unawaited(controller.close());
        }
      }

      void resetIdleTimer() {
        if (idleTimeout == null || closed) return;
        idleTimer?.cancel();
        idleTimer = Timer(idleTimeout, () {
          unawaited(
            cleanup(
              error: TimeoutException(
                '流式响应读取空闲超时 (${idleTimeout.inMilliseconds}ms)',
                idleTimeout,
              ),
            ),
          );
        });
      }

      void startReading() {
        if (started || closed) return;
        started = true;
        resetIdleTimer();
        respSub = resp.listen(
          (List<int> rawPart) {
            if (closed) return;
            resetIdleTimer();
            if (rawPart.isEmpty) return;
            if (totalBytes + rawPart.length > effectiveMaxBytes) {
              unawaited(
                cleanup(
                  error: StateError(
                    '流式响应体积超过 $effectiveMaxBytes bytes 安全上限',
                  ),
                ),
              );
              return;
            }
            totalBytes += rawPart.length;
            final chunk = rawPart is Uint8List
                ? rawPart
                : Uint8List.fromList(rawPart);
            if (onChunk != null) {
              try {
                onChunk(chunk);
              } catch (err) {
                unawaited(cleanup(error: err));
                return;
              }
            }
            if (!controller.isClosed && (onChunk == null || controller.hasListener)) {
              controller.add(chunk);
            }
          },
          onError: (Object err) {
            unawaited(cleanup(error: err));
          },
          onDone: () {
            unawaited(cleanup());
          },
          cancelOnError: true,
        );
      }

      onStreamAbort = (Object? reason) {
        unawaited(
          cleanup(error: reason ?? StateError('AbortError: 请求已中止')),
        );
      };

      controller = StreamController<Uint8List>(
        onListen: startReading,
        onPause: () => respSub?.pause(),
        onResume: () => respSub?.resume(),
        onCancel: () => cleanup(),
      );

      signal?.addListener(onStreamAbort);
      if (onChunk != null) {
        startReading();
      }

      handoffSucceeded = true;
      return MiniAppStreamingHttpResponse(
        status: resp.statusCode,
        statusText: resp.reasonPhrase,
        url: currentUri.toString(),
        headers: respHeaders,
        bodyStream: controller.stream,
        onCancel: () => cleanup(),
        isClosed: () => closed,
      );
    }
  } finally {
    signal?.removeListener(onHandshakeAbort);
    if (!handoffSucceeded) {
      try {
        client.close(force: true);
      } catch (_) {}
    }
  }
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
  MiniAppHostResolver? hostResolver,
  HttpClient Function()? httpClientFactory,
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
    hostResolver: hostResolver,
    httpClientFactory: httpClientFactory,
  );
}

/// Real cross-platform `dart:io` Server-Sent Events (`EventSource`) handle.
///
/// Reuses [openStreamingRequest] so every connection inherits SSRF/DNS
/// fail-closed validation, loopback direct proxy bypass, redirect validation,
/// and strict single-frame / total-stream byte caps.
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
    MiniAppHostResolver? hostResolver,
    HttpClient Function()? httpClientFactory,
  }) : _lastEventId = lastEventId ?? '' {
    _externalSignal = signal;
    if (signal != null) {
      if (signal.aborted) {
        _internalSignal.abort(signal.reason);
      } else {
        _externalAbortListener = (Object? reason) {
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
        treatInitialHostAsExternalForTest: treatInitialHostAsExternalForTest,
        hostResolver: hostResolver,
        httpClientFactory: httpClientFactory,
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
    required bool treatInitialHostAsExternalForTest,
    required MiniAppHostResolver? hostResolver,
    required HttpClient Function()? httpClientFactory,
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
    if (!hasAccept) {
      reqHeaders['Accept'] = 'text/event-stream';
    }
    if (!hasCacheControl) {
      reqHeaders['Cache-Control'] = 'no-cache';
    }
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
        treatInitialHostAsExternalForTest: treatInitialHostAsExternalForTest,
        hostResolver: hostResolver,
        httpClientFactory: httpClientFactory,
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
        onRetryChanged: (ms) {
          _retryMs = ms;
        },
        onEvent: (MiniAppSseEvent event) {
          if (_readyState == closed) return;
          _lastEventId = event.lastEventId;
          if (event.retryMs != null) {
            _retryMs = event.retryMs;
          }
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

/// Real sandboxed filesystem rooted under `<systemTemp>/grassbag_miniapps/<safeAppId>/`
/// with strict path-traversal containment, per-file/total disk quotas, bounded I/O,
/// and non-following symlink guards so Mini-Apps can read/write files safely.
class MiniAppFileSandbox {
  /// Default maximum size permitted for a single sandbox file (16 MiB).
  static const int defaultMaxSingleFileBytes = 16 * 1024 * 1024;

  /// Default maximum total regular-file disk usage per mini-app sandbox (64 MiB).
  static const int defaultMaxSandboxTotalBytes = 64 * 1024 * 1024;

  static const int _ioChunkSize = 64 * 1024;

  MiniAppFileSandbox(
    String appId, {
    this.maxSingleFileBytes = defaultMaxSingleFileBytes,
    this.maxSandboxTotalBytes = defaultMaxSandboxTotalBytes,
  }) : _safeId = _sanitizeSandboxAppId(appId) {
    if (maxSingleFileBytes <= 0) {
      throw ArgumentError.value(
        maxSingleFileBytes,
        'maxSingleFileBytes',
        '单文件大小上限必须大于 0',
      );
    }
    if (maxSandboxTotalBytes <= 0) {
      throw ArgumentError.value(
        maxSandboxTotalBytes,
        'maxSandboxTotalBytes',
        '沙盒总配额上限必须大于 0',
      );
    }
    final normBase = _lexicalNormalizePosix(_stripTrailingSlash(_normalizeSlashes(_baseDir.path)));
    final normRoot = _lexicalNormalizePosix(_stripTrailingSlash(_normalizeSlashes(_rootDir.path)));
    if (normRoot == normBase || !_isWithinCanonicalRoot(normRoot, normBase)) {
      throw StateError('沙盒根目录越界，拒绝初始化: $_safeId');
    }
  }

  final String _safeId;

  /// Maximum bytes allowed for any single file read, written, appended, copied, or synced.
  final int maxSingleFileBytes;

  /// Maximum total regular-file bytes allowed across this mini-app's sandbox directory.
  final int maxSandboxTotalBytes;

  /// Optional test hook invoked after a temp file is written and flushed in
  /// [syncPackageFiles], immediately before final target-type verification and
  /// atomic rename. Intended exclusively for deterministic TOCTOU and failure tests.
  void Function(String targetPath, String tempPath)? debugBeforeAtomicRename;

  static String get _basePath =>
      '${_stripTrailingSlash(_normalizeSlashes(Directory.systemTemp.path))}/grassbag_miniapps';

  static Directory get _baseDir => Directory(_basePath);

  Directory get _rootDir => Directory('$_basePath/$_safeId');

  String get rootPath => _rootDir.path;
  String get documentsPath => '${_rootDir.path}/Documents';
  String get tempPath => '${_rootDir.path}/tmp';

  String _resolveInsideSandbox(
    String rawPath, {
    bool allowLeafSymlinkOutside = false,
  }) {
    if (rawPath.contains('\u0000')) {
      throw FileSystemException('路径包含非法空字节', rawPath);
    }
    final root = _stripTrailingSlash(_normalizeSlashes(_rootDir.path));
    final rootExists = _rootDir.existsSync();
    final canonicalRoot = rootExists
        ? _stripTrailingSlash(_normalizeSlashes(_rootDir.resolveSymbolicLinksSync()))
        : root;

    var p = _normalizeSlashes(rawPath).trim();
    if (p == root || p == '$root/' || p == canonicalRoot || p == '$canonicalRoot/') {
      return root;
    }
    if (p.startsWith('$root/')) {
      p = p.substring(root.length + 1);
    } else if (canonicalRoot != root && p.startsWith('$canonicalRoot/')) {
      p = p.substring(canonicalRoot.length + 1);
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
    final resolved = '$root/${safeParts.join('/')}';

    // Symlink escape verification: inspect every existing path prefix (and leaf)
    // so neither an existing symlink nor a dangling symlink can escape `canonicalRoot`.
    if (rootExists) {
      var cursor = root;
      for (var i = 0; i < safeParts.length; i++) {
        final seg = safeParts[i];
        final isLeaf = i == safeParts.length - 1;
        cursor = '$cursor/$seg';
        final entityType = FileSystemEntity.typeSync(cursor, followLinks: false);
        if (entityType == FileSystemEntityType.notFound) {
          break;
        }
        if (entityType == FileSystemEntityType.link) {
          if (allowLeafSymlinkOutside && isLeaf) {
            // Caller (remove / removeSync) checks followLinks: false and unlinks
            // only the symlink node itself without following its external target.
            continue;
          }
          final targetExists =
              FileSystemEntity.typeSync(cursor, followLinks: true) != FileSystemEntityType.notFound;
          if (targetExists) {
            final realTarget =
                _stripTrailingSlash(_normalizeSlashes(File(cursor).resolveSymbolicLinksSync()));
            if (!_isWithinCanonicalRoot(realTarget, canonicalRoot)) {
              throw FileSystemException('路径符号链接越界，拒绝访问沙盒外路径', rawPath);
            }
          } else {
            // Dangling symlink: resolve link target relative to canonical parent and reject escapes
            final linkTarget = _normalizeSlashes(Link(cursor).targetSync());
            final parentReal = _stripTrailingSlash(
              _normalizeSlashes(Directory(cursor).parent.resolveSymbolicLinksSync()),
            );
            final candidateTarget = _isAbsoluteFsPath(linkTarget)
                ? _lexicalNormalizePosix(linkTarget)
                : _lexicalNormalizePosix('$parentReal/$linkTarget');
            if (!_isWithinCanonicalRoot(candidateTarget, canonicalRoot)) {
              throw FileSystemException('悬空符号链接指向沙盒外路径，已拦截', rawPath);
            }
          }
        } else {
          final realCur =
              _stripTrailingSlash(_normalizeSlashes(File(cursor).resolveSymbolicLinksSync()));
          if (!_isWithinCanonicalRoot(realCur, canonicalRoot)) {
            throw FileSystemException('路径解析越界，拒绝访问沙盒外路径', rawPath);
          }
        }
      }
    }

    return resolved;
  }

  /// Sums regular file sizes inside `_rootDir` without ever following symbolic links.
  int _calculateSandboxUsageBytesSync() {
    if (FileSystemEntity.typeSync(_rootDir.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return 0;
    }
    var total = 0;
    final stack = <Directory>[_rootDir];
    while (stack.isNotEmpty) {
      final dir = stack.removeLast();
      if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        continue;
      }
      List<FileSystemEntity> entries;
      try {
        entries = dir.listSync(recursive: false, followLinks: false);
      } on FileSystemException {
        continue;
      }
      for (final entity in entries) {
        final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
        if (type == FileSystemEntityType.directory) {
          stack.add(Directory(entity.path));
        } else if (type == FileSystemEntityType.file) {
          try {
            total += File(entity.path).lengthSync();
          } on FileSystemException {
            // Ignore files concurrently removed during scan.
          }
        }
      }
    }
    return total;
  }

  /// Async equivalent of [_calculateSandboxUsageBytesSync], strictly `followLinks: false`.
  Future<int> _calculateSandboxUsageBytes() async {
    if (FileSystemEntity.typeSync(_rootDir.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return 0;
    }
    var total = 0;
    final stack = <Directory>[_rootDir];
    while (stack.isNotEmpty) {
      final dir = stack.removeLast();
      if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        continue;
      }
      try {
        await for (final entity in dir.list(recursive: false, followLinks: false)) {
          final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
          if (type == FileSystemEntityType.directory) {
            stack.add(Directory(entity.path));
          } else if (type == FileSystemEntityType.file) {
            try {
              total += await File(entity.path).length();
            } on FileSystemException {
              // Ignore files concurrently removed during scan.
            }
          }
        }
      } on FileSystemException {
        continue;
      }
    }
    return total;
  }

  int _existingRegularFileSizeForWriteSync(String resolved, String displayPath) {
    final entityType = FileSystemEntity.typeSync(resolved, followLinks: false);
    if (entityType == FileSystemEntityType.notFound) {
      return 0;
    }
    if (entityType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：拒绝写入符号链接目标', displayPath);
    }
    if (entityType != FileSystemEntityType.file) {
      throw FileSystemException('目标路径不是普通文件', displayPath);
    }
    return File(resolved).lengthSync();
  }

  Future<int> _existingRegularFileSizeForWrite(String resolved, String displayPath) async {
    final entityType = FileSystemEntity.typeSync(resolved, followLinks: false);
    if (entityType == FileSystemEntityType.notFound) {
      return 0;
    }
    if (entityType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：拒绝写入符号链接目标', displayPath);
    }
    if (entityType != FileSystemEntityType.file) {
      throw FileSystemException('目标路径不是普通文件', displayPath);
    }
    return File(resolved).length();
  }

  Uint8List _readFileBytesBoundedSync(String resolved, String displayPath) {
    final entityType = FileSystemEntity.typeSync(resolved, followLinks: false);
    if (entityType == FileSystemEntityType.notFound) {
      throw FileSystemException('文件不存在', displayPath);
    }
    if (entityType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：拒绝读取符号链接文件', displayPath);
    }
    if (entityType != FileSystemEntityType.file) {
      throw FileSystemException('目标路径不是普通文件', displayPath);
    }
    final raf = File(resolved).openSync(mode: FileMode.read);
    try {
      final declaredLength = raf.lengthSync();
      if (declaredLength > maxSingleFileBytes) {
        throw FileSystemException(
          '文件大小超过单文件上限 ($declaredLength > $maxSingleFileBytes bytes)',
          displayPath,
        );
      }
      final builder = BytesBuilder(copy: false);
      final buffer = Uint8List(_ioChunkSize);
      var totalRead = 0;
      while (true) {
        final remaining = maxSingleFileBytes - totalRead;
        final toRead = remaining > 0
            ? (remaining + 1 < buffer.length ? remaining + 1 : buffer.length)
            : 1;
        final n = raf.readIntoSync(buffer, 0, toRead);
        if (n <= 0) break;
        totalRead += n;
        if (totalRead > maxSingleFileBytes) {
          throw FileSystemException(
            '文件读取超过单文件上限 ($maxSingleFileBytes bytes)',
            displayPath,
          );
        }
        builder.add(buffer.sublist(0, n));
      }
      return builder.takeBytes();
    } finally {
      try {
        raf.closeSync();
      } catch (_) {}
    }
  }

  Future<Uint8List> _readFileBytesBounded(String resolved, String displayPath) async {
    final entityType = FileSystemEntity.typeSync(resolved, followLinks: false);
    if (entityType == FileSystemEntityType.notFound) {
      throw FileSystemException('文件不存在', displayPath);
    }
    if (entityType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：拒绝读取符号链接文件', displayPath);
    }
    if (entityType != FileSystemEntityType.file) {
      throw FileSystemException('目标路径不是普通文件', displayPath);
    }
    final raf = await File(resolved).open(mode: FileMode.read);
    try {
      final declaredLength = await raf.length();
      if (declaredLength > maxSingleFileBytes) {
        throw FileSystemException(
          '文件大小超过单文件上限 ($declaredLength > $maxSingleFileBytes bytes)',
          displayPath,
        );
      }
      final builder = BytesBuilder(copy: false);
      final buffer = Uint8List(_ioChunkSize);
      var totalRead = 0;
      while (true) {
        final remaining = maxSingleFileBytes - totalRead;
        final toRead = remaining > 0
            ? (remaining + 1 < buffer.length ? remaining + 1 : buffer.length)
            : 1;
        final n = await raf.readInto(buffer, 0, toRead);
        if (n <= 0) break;
        totalRead += n;
        if (totalRead > maxSingleFileBytes) {
          throw FileSystemException(
            '文件读取超过单文件上限 ($maxSingleFileBytes bytes)',
            displayPath,
          );
        }
        builder.add(buffer.sublist(0, n));
      }
      return builder.takeBytes();
    } finally {
      try {
        await raf.close();
      } catch (_) {}
    }
  }

  String _createCopyTempPathSync(String parentDir) {
    final random = Random.secure();
    for (var attempt = 0; attempt < 8; attempt++) {
      final token = List<int>.generate(12, (_) => random.nextInt(256))
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      final candidate = '$parentDir/.gb_copy_${pid}_$token.tmp';
      if (FileSystemEntity.typeSync(candidate, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return candidate;
      }
    }
    throw FileSystemException('无法分配安全临时拷贝路径', parentDir);
  }

  Future<void> _deleteDirectoryNoFollow(String dirPath) async {
    final stack = <(String path, bool visited)>[(dirPath, false)];
    while (stack.isNotEmpty) {
      final (currentPath, visited) = stack.removeLast();
      final type = FileSystemEntity.typeSync(currentPath, followLinks: false);
      if (type == FileSystemEntityType.notFound) continue;
      if (type == FileSystemEntityType.link) {
        await Link(currentPath).delete();
        continue;
      }
      if (type != FileSystemEntityType.directory) {
        await File(currentPath).delete();
        continue;
      }
      if (visited) {
        await Directory(currentPath).delete(recursive: false);
        continue;
      }
      stack.add((currentPath, true));
      await for (final child
          in Directory(currentPath).list(recursive: false, followLinks: false)) {
        final childType = FileSystemEntity.typeSync(child.path, followLinks: false);
        if (childType == FileSystemEntityType.link) {
          await Link(child.path).delete();
        } else if (childType == FileSystemEntityType.directory) {
          stack.add((child.path, false));
        } else if (childType != FileSystemEntityType.notFound) {
          await File(child.path).delete();
        }
      }
    }
  }

  void _deleteDirectoryNoFollowSync(String dirPath) {
    final stack = <(String path, bool visited)>[(dirPath, false)];
    while (stack.isNotEmpty) {
      final (currentPath, visited) = stack.removeLast();
      final type = FileSystemEntity.typeSync(currentPath, followLinks: false);
      if (type == FileSystemEntityType.notFound) continue;
      if (type == FileSystemEntityType.link) {
        Link(currentPath).deleteSync();
        continue;
      }
      if (type != FileSystemEntityType.directory) {
        File(currentPath).deleteSync();
        continue;
      }
      if (visited) {
        Directory(currentPath).deleteSync(recursive: false);
        continue;
      }
      stack.add((currentPath, true));
      for (final child
          in Directory(currentPath).listSync(recursive: false, followLinks: false)) {
        final childType = FileSystemEntity.typeSync(child.path, followLinks: false);
        if (childType == FileSystemEntityType.link) {
          Link(child.path).deleteSync();
        } else if (childType == FileSystemEntityType.directory) {
          stack.add((child.path, false));
        } else if (childType != FileSystemEntityType.notFound) {
          File(child.path).deleteSync();
        }
      }
    }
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
    final bytes = await readAsBytes(path);
    return utf8.decode(bytes);
  }

  Future<Uint8List> readAsBytes(String path) async {
    final resolved = _resolveInsideSandbox(path);
    return _readFileBytesBounded(resolved, path);
  }

  Future<void> writeAsString(String path, String content) async {
    if (content.length > maxSingleFileBytes) {
      throw FileSystemException(
        '写入内容超过单文件上限 (${content.length} > $maxSingleFileBytes bytes)',
        path,
      );
    }
    await writeAsBytes(path, utf8.encode(content));
  }

  Future<void> appendText(String path, String content) async {
    if (content.length > maxSingleFileBytes) {
      throw FileSystemException(
        '追加内容超过单文件上限 (${content.length} > $maxSingleFileBytes bytes)',
        path,
      );
    }
    final appendBytes = utf8.encode(content);
    if (appendBytes.length > maxSingleFileBytes) {
      throw FileSystemException(
        '追加内容超过单文件上限 (${appendBytes.length} > $maxSingleFileBytes bytes)',
        path,
      );
    }
    await _ensureBase();
    final resolved = _resolveInsideSandbox(path);
    final existingBytes = await _existingRegularFileSizeForWrite(resolved, path);
    final projectedFileBytes = existingBytes + appendBytes.length;
    if (projectedFileBytes > maxSingleFileBytes) {
      throw FileSystemException(
        '追加后文件大小超过单文件上限 ($projectedFileBytes > $maxSingleFileBytes bytes)',
        path,
      );
    }
    final currentTotal = await _calculateSandboxUsageBytes();
    final projectedTotal = currentTotal + appendBytes.length;
    if (projectedTotal > maxSandboxTotalBytes) {
      throw FileSystemException(
        '追加后沙盒磁盘总配额超限 ($projectedTotal > $maxSandboxTotalBytes bytes)',
        path,
      );
    }
    final file = File(resolved);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(appendBytes, mode: FileMode.append);
  }

  Future<void> writeAsBytes(String path, Uint8List bytes) async {
    if (bytes.length > maxSingleFileBytes) {
      throw FileSystemException(
        '写入大小超过单文件上限 (${bytes.length} > $maxSingleFileBytes bytes)',
        path,
      );
    }
    await _ensureBase();
    final resolved = _resolveInsideSandbox(path);
    final existingBytes = await _existingRegularFileSizeForWrite(resolved, path);
    final currentTotal = await _calculateSandboxUsageBytes();
    final baseTotal = currentTotal >= existingBytes ? currentTotal - existingBytes : 0;
    final projectedTotal = baseTotal + bytes.length;
    if (projectedTotal > maxSandboxTotalBytes) {
      throw FileSystemException(
        '写入后沙盒磁盘总配额超限 ($projectedTotal > $maxSandboxTotalBytes bytes)',
        path,
      );
    }
    final file = File(resolved);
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

  String _canonicalizeSandboxPathSync(String resolvedPath) {
    final normalized = _stripTrailingSlash(_normalizeSlashes(resolvedPath));
    try {
      final type = FileSystemEntity.typeSync(normalized, followLinks: true);
      if (type != FileSystemEntityType.notFound) {
        return _stripTrailingSlash(
          _normalizeSlashes(File(normalized).resolveSymbolicLinksSync()),
        );
      }
      final parts = normalized.split('/');
      final tail = <String>[];
      while (parts.length > 1) {
        tail.insert(0, parts.removeLast());
        var prefix = parts.join('/');
        if (prefix.isEmpty) prefix = '/';
        if (FileSystemEntity.typeSync(prefix, followLinks: true) !=
            FileSystemEntityType.notFound) {
          final realPrefix = _stripTrailingSlash(
            _normalizeSlashes(Directory(prefix).resolveSymbolicLinksSync()),
          );
          return '$realPrefix/${tail.join('/')}';
        }
      }
    } catch (_) {}
    return normalized;
  }

  bool _isSameFilePathSync(String resolvedA, String resolvedB) {
    final canonA = _canonicalizeSandboxPathSync(resolvedA);
    final canonB = _canonicalizeSandboxPathSync(resolvedB);
    if (canonA == canonB) return true;
    if (canonA.toLowerCase() == canonB.toLowerCase()) {
      if (Platform.isWindows) return true;
      if (FileSystemEntity.typeSync(canonA, followLinks: true) !=
              FileSystemEntityType.notFound &&
          FileSystemEntity.typeSync(canonB, followLinks: true) !=
              FileSystemEntityType.notFound) {
        final parentA = File(canonA).parent;
        final parentB = File(canonB).parent;
        final normParentA = _stripTrailingSlash(_normalizeSlashes(parentA.path));
        final normParentB = _stripTrailingSlash(_normalizeSlashes(parentB.path));
        if (normParentA.toLowerCase() == normParentB.toLowerCase()) {
          final baseLower = canonA.split('/').last.toLowerCase();
          try {
            final matches = parentA
                .listSync(followLinks: false)
                .where(
                  (e) =>
                      _normalizeSlashes(e.path).split('/').last.toLowerCase() ==
                      baseLower,
                )
                .length;
            if (matches == 1) return true;
          } catch (_) {
            if (Platform.isMacOS) return true;
          }
        }
      }
    }
    return false;
  }

  bool _isProtectedSandboxRootSync(String resolved) {
    final normResolved = _stripTrailingSlash(_normalizeSlashes(resolved));
    final protectedPaths = <String>[
      _stripTrailingSlash(_normalizeSlashes(_rootDir.path)),
      _stripTrailingSlash(_normalizeSlashes(documentsPath)),
      _stripTrailingSlash(_normalizeSlashes(tempPath)),
    ];
    for (final protectedPath in protectedPaths) {
      if (normResolved == protectedPath) return true;
      if (Platform.isWindows &&
          normResolved.toLowerCase() == protectedPath.toLowerCase()) {
        return true;
      }
      if (_isSameFilePathSync(normResolved, protectedPath)) {
        return true;
      }
    }
    return false;
  }

  Future<void> remove(String path) async {
    final resolved = _resolveInsideSandbox(path, allowLeafSymlinkOutside: true);
    if (_isProtectedSandboxRootSync(resolved)) return;
    final entityType = FileSystemEntity.typeSync(resolved, followLinks: false);
    if (entityType == FileSystemEntityType.notFound) return;
    if (entityType == FileSystemEntityType.link) {
      await Link(resolved).delete();
      return;
    }
    if (entityType == FileSystemEntityType.directory) {
      await _deleteDirectoryNoFollow(resolved);
      return;
    }
    await File(resolved).delete();
  }

  /// Asynchronously deletes the entire `<appId>` sandbox root directory after strict
  /// lexical and canonical containment verification. Safe no-op when the directory does
  /// not exist (never recreates `Documents/` or `tmp/`).
  Future<void> purgeSandbox() async {
    final rootDir = _rootDir;
    final baseDir = _baseDir;
    final normBaseLex =
        _lexicalNormalizePosix(_stripTrailingSlash(_normalizeSlashes(baseDir.path)));
    final normRootLex =
        _lexicalNormalizePosix(_stripTrailingSlash(_normalizeSlashes(rootDir.path)));
    if (normRootLex == normBaseLex || !_isWithinCanonicalRoot(normRootLex, normBaseLex)) {
      throw FileSystemException('沙盒根目录越界，拒绝执行卸载清理', rootDir.path);
    }

    // Fast-path existence check via lstat (followLinks: false) before dispatching
    // async dart:io work. When no sandbox exists on disk (the common case for
    // mini-apps that never touched FileManager, as well as widget tests running
    // inside FakeAsync), returning immediately avoids awaiting real OS I/O inside
    // GbMiniAppRegistry's serialized _write queue.
    final entityType = FileSystemEntity.typeSync(rootDir.path, followLinks: false);
    if (entityType == FileSystemEntityType.notFound) return;

    if (!await baseDir.exists()) return;
    final canonicalBase =
        _stripTrailingSlash(_normalizeSlashes(await baseDir.resolveSymbolicLinks()));

    if (entityType == FileSystemEntityType.link) {
      final canonicalParent =
          _stripTrailingSlash(_normalizeSlashes(await rootDir.parent.resolveSymbolicLinks()));
      if (canonicalParent != canonicalBase) {
        throw FileSystemException('沙盒符号链接父目录越界，拒绝执行卸载清理', rootDir.path);
      }
      try {
        await Link(rootDir.path).delete();
      } on FileSystemException {
        if (await FileSystemEntity.type(rootDir.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          rethrow;
        }
      }
      return;
    }

    final canonicalRoot =
        _stripTrailingSlash(_normalizeSlashes(await rootDir.resolveSymbolicLinks()));
    if (canonicalRoot == canonicalBase || !_isWithinCanonicalRoot(canonicalRoot, canonicalBase)) {
      throw FileSystemException('沙盒真实路径越界，拒绝执行卸载清理', rootDir.path);
    }

    try {
      if (entityType == FileSystemEntityType.directory) {
        await _deleteDirectoryNoFollow(rootDir.path);
      } else if (entityType == FileSystemEntityType.file) {
        await File(rootDir.path).delete();
      }
    } on FileSystemException {
      if (await FileSystemEntity.type(rootDir.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        rethrow;
      }
    }
  }

  Future<void> copyFile(String src, String dst) async {
    await _ensureBase();
    final resolvedSrc = _resolveInsideSandbox(src);
    final resolvedDst = _resolveInsideSandbox(dst);
    final srcType = FileSystemEntity.typeSync(resolvedSrc, followLinks: false);
    if (srcType == FileSystemEntityType.notFound) {
      throw FileSystemException('文件不存在', src);
    }
    if (srcType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：拒绝拷贝符号链接文件', src);
    }
    if (srcType != FileSystemEntityType.file) {
      throw FileSystemException('源路径不是普通文件', src);
    }

    final srcRaf = await File(resolvedSrc).open(mode: FileMode.read);
    RandomAccessFile? tmpRaf;
    File? tmpFile;
    try {
      final declaredSrcSize = await srcRaf.length();
      if (declaredSrcSize > maxSingleFileBytes) {
        throw FileSystemException(
          '源文件大小超过单文件上限 ($declaredSrcSize > $maxSingleFileBytes bytes)',
          src,
        );
      }

      final existingDstBytes = await _existingRegularFileSizeForWrite(resolvedDst, dst);

      if (_isSameFilePathSync(resolvedSrc, resolvedDst)) {
        final currentTotal = await _calculateSandboxUsageBytes();
        if (currentTotal > maxSandboxTotalBytes) {
          throw FileSystemException(
            '沙盒磁盘总配额超限 ($currentTotal > $maxSandboxTotalBytes bytes)',
            dst,
          );
        }
        return;
      }

      final currentTotal = await _calculateSandboxUsageBytes();
      final baseTotal = currentTotal >= existingDstBytes ? currentTotal - existingDstBytes : 0;
      final remainingQuota = maxSandboxTotalBytes - baseTotal;
      if (remainingQuota < 0 || declaredSrcSize > remainingQuota) {
        throw FileSystemException(
          '沙盒磁盘总配额不足 (${baseTotal + declaredSrcSize} > $maxSandboxTotalBytes bytes)',
          dst,
        );
      }
      final effectiveLimit =
          remainingQuota < maxSingleFileBytes ? remainingQuota : maxSingleFileBytes;

      final dstFile = File(resolvedDst);
      await dstFile.parent.create(recursive: true);
      tmpFile = File(_createCopyTempPathSync(dstFile.parent.path));
      tmpRaf = await tmpFile.open(mode: FileMode.writeOnly);

      final buffer = Uint8List(_ioChunkSize);
      var copiedBytes = 0;
      while (true) {
        final remaining = effectiveLimit - copiedBytes;
        final toRead = remaining > 0
            ? (remaining + 1 < buffer.length ? remaining + 1 : buffer.length)
            : 1;
        final n = await srcRaf.readInto(buffer, 0, toRead);
        if (n <= 0) break;
        copiedBytes += n;
        if (copiedBytes > effectiveLimit) {
          throw FileSystemException(
            '文件拷贝期间体积超过允许上限 ($effectiveLimit bytes)',
            dst,
          );
        }
        await tmpRaf.writeFrom(buffer, 0, n);
      }

      await tmpRaf.flush();
      await tmpRaf.close();
      tmpRaf = null;

      final postDstType = FileSystemEntity.typeSync(resolvedDst, followLinks: false);
      if (postDstType == FileSystemEntityType.link) {
        throw FileSystemException('安全策略拦截：拒绝写入符号链接目标', dst);
      }
      if (postDstType != FileSystemEntityType.notFound &&
          postDstType != FileSystemEntityType.file) {
        throw FileSystemException('目标路径不是普通文件', dst);
      }

      await tmpFile.rename(resolvedDst);
      tmpFile = null;
    } finally {
      try {
        await srcRaf.close();
      } catch (_) {}
      if (tmpRaf != null) {
        try {
          await tmpRaf.close();
        } catch (_) {}
      }
      if (tmpFile != null) {
        try {
          if (FileSystemEntity.typeSync(tmpFile.path, followLinks: false) ==
              FileSystemEntityType.file) {
            await tmpFile.delete();
          }
        } catch (_) {}
      }
    }
  }

  Future<void> moveFile(String src, String dst) async {
    final resolvedSrc = _resolveInsideSandbox(src);
    final resolvedDst = _resolveInsideSandbox(dst);
    if (_isSameFilePathSync(resolvedSrc, resolvedDst)) {
      if (!await File(resolvedSrc).exists()) {
        throw FileSystemException('文件不存在', src);
      }
      return;
    }
    await copyFile(src, dst);
    await remove(src);
  }

  void _ensureBaseSync() {
    final rootType = FileSystemEntity.typeSync(_rootDir.path, followLinks: false);
    if (rootType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：沙盒根目录为符号链接', _rootDir.path);
    }
    if (rootType != FileSystemEntityType.notFound &&
        rootType != FileSystemEntityType.directory) {
      throw FileSystemException('沙盒根目录不是目录', _rootDir.path);
    }
    final docsType = FileSystemEntity.typeSync(documentsPath, followLinks: false);
    if (docsType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：沙盒 Documents 目录为符号链接', documentsPath);
    }
    final tmpType = FileSystemEntity.typeSync(tempPath, followLinks: false);
    if (tmpType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：沙盒 tmp 目录为符号链接', tempPath);
    }
    Directory(documentsPath).createSync(recursive: true);
    Directory(tempPath).createSync(recursive: true);
  }

  bool existsSync(String path) {
    final resolved = _resolveInsideSandbox(path);
    return File(resolved).existsSync() || Directory(resolved).existsSync();
  }

  bool isDirectorySync(String path) => Directory(_resolveInsideSandbox(path)).existsSync();

  String readAsStringSync(String path) {
    final bytes = readAsBytesSync(path);
    return utf8.decode(bytes);
  }

  Uint8List readAsBytesSync(String path) {
    final resolved = _resolveInsideSandbox(path);
    return _readFileBytesBoundedSync(resolved, path);
  }

  void writeAsStringSync(String path, String content) {
    if (content.length > maxSingleFileBytes) {
      throw FileSystemException(
        '写入内容超过单文件上限 (${content.length} > $maxSingleFileBytes bytes)',
        path,
      );
    }
    writeAsBytesSync(path, utf8.encode(content));
  }

  void appendTextSync(String path, String content) {
    if (content.length > maxSingleFileBytes) {
      throw FileSystemException(
        '追加内容超过单文件上限 (${content.length} > $maxSingleFileBytes bytes)',
        path,
      );
    }
    final appendBytes = utf8.encode(content);
    if (appendBytes.length > maxSingleFileBytes) {
      throw FileSystemException(
        '追加内容超过单文件上限 (${appendBytes.length} > $maxSingleFileBytes bytes)',
        path,
      );
    }
    _ensureBaseSync();
    final resolved = _resolveInsideSandbox(path);
    final existingBytes = _existingRegularFileSizeForWriteSync(resolved, path);
    final projectedFileBytes = existingBytes + appendBytes.length;
    if (projectedFileBytes > maxSingleFileBytes) {
      throw FileSystemException(
        '追加后文件大小超过单文件上限 ($projectedFileBytes > $maxSingleFileBytes bytes)',
        path,
      );
    }
    final currentTotal = _calculateSandboxUsageBytesSync();
    final projectedTotal = currentTotal + appendBytes.length;
    if (projectedTotal > maxSandboxTotalBytes) {
      throw FileSystemException(
        '追加后沙盒磁盘总配额超限 ($projectedTotal > $maxSandboxTotalBytes bytes)',
        path,
      );
    }
    final file = File(resolved);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(appendBytes, mode: FileMode.append);
  }

  void writeAsBytesSync(String path, Uint8List bytes) {
    if (bytes.length > maxSingleFileBytes) {
      throw FileSystemException(
        '写入大小超过单文件上限 (${bytes.length} > $maxSingleFileBytes bytes)',
        path,
      );
    }
    _ensureBaseSync();
    final resolved = _resolveInsideSandbox(path);
    final existingBytes = _existingRegularFileSizeForWriteSync(resolved, path);
    final currentTotal = _calculateSandboxUsageBytesSync();
    final baseTotal = currentTotal >= existingBytes ? currentTotal - existingBytes : 0;
    final projectedTotal = baseTotal + bytes.length;
    if (projectedTotal > maxSandboxTotalBytes) {
      throw FileSystemException(
        '写入后沙盒磁盘总配额超限 ($projectedTotal > $maxSandboxTotalBytes bytes)',
        path,
      );
    }
    final file = File(resolved);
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
    final resolved = _resolveInsideSandbox(path, allowLeafSymlinkOutside: true);
    if (_isProtectedSandboxRootSync(resolved)) return;
    final entityType = FileSystemEntity.typeSync(resolved, followLinks: false);
    if (entityType == FileSystemEntityType.notFound) return;
    if (entityType == FileSystemEntityType.link) {
      Link(resolved).deleteSync();
      return;
    }
    if (entityType == FileSystemEntityType.directory) {
      _deleteDirectoryNoFollowSync(resolved);
      return;
    }
    File(resolved).deleteSync();
  }

  void copyFileSync(String src, String dst) {
    _ensureBaseSync();
    final resolvedSrc = _resolveInsideSandbox(src);
    final resolvedDst = _resolveInsideSandbox(dst);
    final srcType = FileSystemEntity.typeSync(resolvedSrc, followLinks: false);
    if (srcType == FileSystemEntityType.notFound) {
      throw FileSystemException('文件不存在', src);
    }
    if (srcType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：拒绝拷贝符号链接文件', src);
    }
    if (srcType != FileSystemEntityType.file) {
      throw FileSystemException('源路径不是普通文件', src);
    }

    final srcRaf = File(resolvedSrc).openSync(mode: FileMode.read);
    RandomAccessFile? tmpRaf;
    File? tmpFile;
    try {
      final declaredSrcSize = srcRaf.lengthSync();
      if (declaredSrcSize > maxSingleFileBytes) {
        throw FileSystemException(
          '源文件大小超过单文件上限 ($declaredSrcSize > $maxSingleFileBytes bytes)',
          src,
        );
      }

      final existingDstBytes = _existingRegularFileSizeForWriteSync(resolvedDst, dst);

      if (_isSameFilePathSync(resolvedSrc, resolvedDst)) {
        final currentTotal = _calculateSandboxUsageBytesSync();
        if (currentTotal > maxSandboxTotalBytes) {
          throw FileSystemException(
            '沙盒磁盘总配额超限 ($currentTotal > $maxSandboxTotalBytes bytes)',
            dst,
          );
        }
        return;
      }

      final currentTotal = _calculateSandboxUsageBytesSync();
      final baseTotal = currentTotal >= existingDstBytes ? currentTotal - existingDstBytes : 0;
      final remainingQuota = maxSandboxTotalBytes - baseTotal;
      if (remainingQuota < 0 || declaredSrcSize > remainingQuota) {
        throw FileSystemException(
          '沙盒磁盘总配额不足 (${baseTotal + declaredSrcSize} > $maxSandboxTotalBytes bytes)',
          dst,
        );
      }
      final effectiveLimit =
          remainingQuota < maxSingleFileBytes ? remainingQuota : maxSingleFileBytes;

      final dstFile = File(resolvedDst);
      dstFile.parent.createSync(recursive: true);
      tmpFile = File(_createCopyTempPathSync(dstFile.parent.path));
      tmpRaf = tmpFile.openSync(mode: FileMode.writeOnly);

      final buffer = Uint8List(_ioChunkSize);
      var copiedBytes = 0;
      while (true) {
        final remaining = effectiveLimit - copiedBytes;
        final toRead = remaining > 0
            ? (remaining + 1 < buffer.length ? remaining + 1 : buffer.length)
            : 1;
        final n = srcRaf.readIntoSync(buffer, 0, toRead);
        if (n <= 0) break;
        copiedBytes += n;
        if (copiedBytes > effectiveLimit) {
          throw FileSystemException(
            '文件拷贝期间体积超过允许上限 ($effectiveLimit bytes)',
            dst,
          );
        }
        tmpRaf.writeFromSync(buffer, 0, n);
      }

      tmpRaf.flushSync();
      tmpRaf.closeSync();
      tmpRaf = null;

      final postDstType = FileSystemEntity.typeSync(resolvedDst, followLinks: false);
      if (postDstType == FileSystemEntityType.link) {
        throw FileSystemException('安全策略拦截：拒绝写入符号链接目标', dst);
      }
      if (postDstType != FileSystemEntityType.notFound &&
          postDstType != FileSystemEntityType.file) {
        throw FileSystemException('目标路径不是普通文件', dst);
      }

      tmpFile.renameSync(resolvedDst);
      tmpFile = null;
    } finally {
      try {
        srcRaf.closeSync();
      } catch (_) {}
      if (tmpRaf != null) {
        try {
          tmpRaf.closeSync();
        } catch (_) {}
      }
      if (tmpFile != null) {
        try {
          if (FileSystemEntity.typeSync(tmpFile.path, followLinks: false) ==
              FileSystemEntityType.file) {
            tmpFile.deleteSync();
          }
        } catch (_) {}
      }
    }
  }

  void moveFileSync(String src, String dst) {
    final resolvedSrc = _resolveInsideSandbox(src);
    final resolvedDst = _resolveInsideSandbox(dst);
    if (_isSameFilePathSync(resolvedSrc, resolvedDst)) {
      if (!File(resolvedSrc).existsSync()) {
        throw FileSystemException('文件不存在', src);
      }
      return;
    }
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

  void _assertExistingParentsNoSymlinkSync(
    String resolvedFilePath,
    String displayPath,
  ) {
    final root = _stripTrailingSlash(_normalizeSlashes(_rootDir.path));
    final normalizedTarget = _stripTrailingSlash(_normalizeSlashes(resolvedFilePath));
    if (normalizedTarget == root || !normalizedTarget.startsWith('$root/')) {
      throw FileSystemException('目标路径不是普通文件', displayPath);
    }
    final rootType = FileSystemEntity.typeSync(root, followLinks: false);
    if (rootType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：沙盒根目录为符号链接', displayPath);
    }
    if (rootType != FileSystemEntityType.notFound &&
        rootType != FileSystemEntityType.directory) {
      throw FileSystemException('沙盒根目录不是目录', displayPath);
    }
    if (rootType == FileSystemEntityType.notFound) return;

    final relPath = normalizedTarget.substring(root.length + 1);
    final parts = relPath.split('/').where((s) => s.isNotEmpty).toList();
    if (parts.isEmpty) {
      throw FileSystemException('目标路径不是普通文件', displayPath);
    }
    var cursor = root;
    for (var i = 0; i < parts.length - 1; i++) {
      cursor = '$cursor/${parts[i]}';
      final segType = FileSystemEntity.typeSync(cursor, followLinks: false);
      if (segType == FileSystemEntityType.notFound) {
        break;
      }
      if (segType == FileSystemEntityType.link) {
        throw FileSystemException('安全策略拦截：父目录包含符号链接', displayPath);
      }
      if (segType != FileSystemEntityType.directory) {
        throw FileSystemException('目标父路径不是目录', displayPath);
      }
    }
  }

  String _ensureParentDirectoryNoSymlinkSync(
    String resolvedFilePath,
    String displayPath,
  ) {
    final root = _stripTrailingSlash(_normalizeSlashes(_rootDir.path));
    final normalizedTarget = _stripTrailingSlash(_normalizeSlashes(resolvedFilePath));
    if (normalizedTarget == root || !normalizedTarget.startsWith('$root/')) {
      throw FileSystemException('目标路径不是普通文件', displayPath);
    }

    final rootType = FileSystemEntity.typeSync(root, followLinks: false);
    if (rootType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：沙盒根目录为符号链接', displayPath);
    }
    if (rootType == FileSystemEntityType.notFound) {
      Directory(root).createSync(recursive: true);
    } else if (rootType != FileSystemEntityType.directory) {
      throw FileSystemException('沙盒根目录不是目录', displayPath);
    }

    final relPath = normalizedTarget.substring(root.length + 1);
    final parts = relPath.split('/').where((s) => s.isNotEmpty).toList();
    if (parts.isEmpty) {
      throw FileSystemException('目标路径不是普通文件', displayPath);
    }

    var cursor = root;
    for (var i = 0; i < parts.length - 1; i++) {
      cursor = '$cursor/${parts[i]}';
      final segType = FileSystemEntity.typeSync(cursor, followLinks: false);
      if (segType == FileSystemEntityType.link) {
        throw FileSystemException('安全策略拦截：父目录包含符号链接', displayPath);
      }
      if (segType == FileSystemEntityType.notFound) {
        try {
          Directory(cursor).createSync(recursive: false);
        } on FileSystemException {
          if (FileSystemEntity.typeSync(cursor, followLinks: false) !=
              FileSystemEntityType.directory) {
            rethrow;
          }
        }
        if (FileSystemEntity.typeSync(cursor, followLinks: false) !=
            FileSystemEntityType.directory) {
          throw FileSystemException('安全策略拦截：父目录创建后类型异常', displayPath);
        }
      } else if (segType != FileSystemEntityType.directory) {
        throw FileSystemException('目标父路径不是目录', displayPath);
      }
    }

    final canonicalRoot =
        _stripTrailingSlash(_normalizeSlashes(_rootDir.resolveSymbolicLinksSync()));
    final canonicalParent =
        _stripTrailingSlash(_normalizeSlashes(Directory(cursor).resolveSymbolicLinksSync()));
    if (canonicalParent != canonicalRoot &&
        !_isWithinCanonicalRoot(canonicalParent, canonicalRoot)) {
      throw FileSystemException('安全策略拦截：父目录真实路径越界', displayPath);
    }
    return cursor;
  }

  File _createExclusiveTempFileSync(
    String parentDir, {
    String prefix = '.gb_sync_',
  }) {
    final random = Random.secure();
    for (var attempt = 0; attempt < 16; attempt++) {
      final token = List<int>.generate(12, (_) => random.nextInt(256))
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      final candidate = File('$parentDir/$prefix${pid}_$token.tmp');
      try {
        candidate.createSync(recursive: false, exclusive: true);
        return candidate;
      } on PathExistsException {
        continue;
      } on FileSystemException {
        if (FileSystemEntity.typeSync(candidate.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          continue;
        }
        rethrow;
      }
    }
    throw FileSystemException('无法独占创建安全临时写入文件', parentDir);
  }

  void _writeFileAtomicSync(
    String resolvedPath,
    String displayPath,
    Uint8List bytes,
  ) {
    final parentDir = _ensureParentDirectoryNoSymlinkSync(resolvedPath, displayPath);

    final preType = FileSystemEntity.typeSync(resolvedPath, followLinks: false);
    if (preType == FileSystemEntityType.link) {
      throw FileSystemException('安全策略拦截：拒绝写入符号链接目标', displayPath);
    }
    if (preType != FileSystemEntityType.notFound &&
        preType != FileSystemEntityType.file) {
      throw FileSystemException('目标路径不是普通文件', displayPath);
    }

    RandomAccessFile? tmpRaf;
    File? tmpFile;
    try {
      tmpFile = _createExclusiveTempFileSync(parentDir);
      tmpRaf = tmpFile.openSync(mode: FileMode.writeOnly);
      if (bytes.isNotEmpty) {
        tmpRaf.writeFromSync(bytes);
      }
      tmpRaf.flushSync();
      tmpRaf.closeSync();
      tmpRaf = null;

      debugBeforeAtomicRename?.call(resolvedPath, tmpFile.path);

      if (FileSystemEntity.typeSync(parentDir, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw FileSystemException('安全策略拦截：父目录状态异常', displayPath);
      }
      final canonicalRoot =
          _stripTrailingSlash(_normalizeSlashes(_rootDir.resolveSymbolicLinksSync()));
      final canonicalParent = _stripTrailingSlash(
        _normalizeSlashes(Directory(parentDir).resolveSymbolicLinksSync()),
      );
      if (canonicalParent != canonicalRoot &&
          !_isWithinCanonicalRoot(canonicalParent, canonicalRoot)) {
        throw FileSystemException('安全策略拦截：父目录真实路径越界', displayPath);
      }

      final postType = FileSystemEntity.typeSync(resolvedPath, followLinks: false);
      if (postType == FileSystemEntityType.link) {
        throw FileSystemException('安全策略拦截：拒绝写入符号链接目标', displayPath);
      }
      if (postType != FileSystemEntityType.notFound &&
          postType != FileSystemEntityType.file) {
        throw FileSystemException('目标路径不是普通文件', displayPath);
      }

      if (FileSystemEntity.typeSync(tmpFile.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw FileSystemException('安全策略拦截：临时文件状态异常', displayPath);
      }

      tmpFile.renameSync(resolvedPath);
      tmpFile = null;
    } finally {
      if (tmpRaf != null) {
        try {
          tmpRaf.closeSync();
        } catch (_) {}
      }
      if (tmpFile != null) {
        try {
          if (FileSystemEntity.typeSync(tmpFile.path, followLinks: false) ==
              FileSystemEntityType.file) {
            tmpFile.deleteSync();
          }
        } catch (_) {}
      }
    }
  }

  /// Extracts bundled package files (source + binary data-URL assets) into `Script.directory`
  /// so real exported `.scripting` scripts accessing `Path.join(Script.directory, ...)` work seamlessly!
  ///
  /// Runs synchronously within the calling microtask (without suspending on real `dart:io`
  /// threadpool futures) while enforcing single-file/total-sandbox quotas, symlink checks,
  /// and same-directory exclusive temp-file + rename atomic replacement.
  Future<void> syncPackageFiles(Map<String, String> packageFiles) async {
    if (packageFiles.isEmpty) return;
    _ensureBaseSync();

    final plannedWrites = <String, ({String target, Uint8List bytes, int existingBytes})>{};
    final maxBase64Chars = ((maxSingleFileBytes + 2) ~/ 3) * 4;

    for (final entry in packageFiles.entries) {
      final rel = entry.key.trim();
      if (rel.isEmpty) continue;
      final val = entry.value;
      final target = '$rootPath/$rel';
      final resolved = _resolveInsideSandbox(target);
      _assertExistingParentsNoSymlinkSync(resolved, target);
      final existingBytes = _existingRegularFileSizeForWriteSync(resolved, target);

      Uint8List? bytes;
      if (val.startsWith('data:') && val.contains(';base64,')) {
        final b64 = val.substring(val.indexOf(';base64,') + 8);
        if (b64.length > maxBase64Chars) {
          throw FileSystemException(
            '包资源大小超过单文件上限 ($maxSingleFileBytes bytes)',
            target,
          );
        }
        try {
          bytes = base64Decode(b64);
        } on FormatException {
          // Fall through to text write when payload is not valid base64.
          bytes = null;
        }
      }
      if (bytes == null) {
        if (val.length > maxSingleFileBytes) {
          throw FileSystemException(
            '包文件大小超过单文件上限 (${val.length} > $maxSingleFileBytes bytes)',
            target,
          );
        }
        bytes = utf8.encode(val);
      }
      if (bytes.length > maxSingleFileBytes) {
        throw FileSystemException(
          '包文件大小超过单文件上限 (${bytes.length} > $maxSingleFileBytes bytes)',
          target,
        );
      }
      plannedWrites[resolved] = (
        target: target,
        bytes: bytes,
        existingBytes: existingBytes,
      );
    }

    if (plannedWrites.isEmpty) return;

    final currentTotal = _calculateSandboxUsageBytesSync();
    var replacedExistingBytes = 0;
    var incomingNewBytes = 0;
    for (final item in plannedWrites.values) {
      replacedExistingBytes += item.existingBytes;
      incomingNewBytes += item.bytes.length;
    }
    final baseTotal =
        currentTotal >= replacedExistingBytes ? currentTotal - replacedExistingBytes : 0;
    final projectedTotal = baseTotal + incomingNewBytes;
    if (projectedTotal > maxSandboxTotalBytes) {
      throw FileSystemException(
        '包同步超出沙盒磁盘总配额 ($projectedTotal > $maxSandboxTotalBytes bytes)',
        rootPath,
      );
    }

    final orderedEntries = plannedWrites.entries.toList()
      ..sort((a, b) {
        final deltaA = a.value.bytes.length - a.value.existingBytes;
        final deltaB = b.value.bytes.length - b.value.existingBytes;
        return deltaA.compareTo(deltaB);
      });

    for (final entry in orderedEntries) {
      _writeFileAtomicSync(
        entry.key,
        entry.value.target,
        entry.value.bytes,
      );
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

/// Safely reads bytes from a local file strictly inside [sandboxRoot] (up to 10MB).
/// Resolves symbolic links for both target and parent directory to prevent sandbox escape.
Uint8List? miniAppReadLocalFileBytesSync(
  String path, {
  required String sandboxRoot,
}) {
  final canonicalPath = _resolveExistingFileInsideSandboxSync(path, sandboxRoot);
  if (canonicalPath == null) return null;
  try {
    final f = File(canonicalPath);
    final len = f.lengthSync();
    if (len <= 0 || len > 10 * 1024 * 1024) return null;
    return f.readAsBytesSync();
  } catch (_) {
    return null;
  }
}

/// Asynchronous WebSocket connector signature (defaults to [WebSocket.connect],
/// injectable in tests for deterministic slow-handshake / late-completion testing).
typedef MiniAppWebSocketConnector = Future<WebSocket> Function(
  String url, {
  Iterable<String>? protocols,
  HttpClient? customClient,
});

/// Real cross-platform `dart:io` WebSocket handle for Android, iOS, macOS, Windows, and Linux.
class MiniAppWebSocketHandle {
  MiniAppWebSocketHandle.connect(
    String url, {
    List<String>? protocols,
    this.onOpen,
    this.onMessage,
    this.onError,
    this.onClose,
    MiniAppHostResolver? hostResolver,
    Duration connectTimeout = const Duration(seconds: 15),
    HttpClient Function()? httpClientFactory,
    MiniAppWebSocketConnector? webSocketConnector,
  }) {
    unawaited(
      _open(
        url,
        protocols,
        hostResolver: hostResolver,
        connectTimeout: connectTimeout,
        httpClientFactory: httpClientFactory,
        webSocketConnector: webSocketConnector,
      ),
    );
  }

  final void Function()? onOpen;
  final void Function(Object data)? onMessage;
  final void Function(String error)? onError;
  final void Function(int code, String reason)? onClose;

  HttpClient? _connectingClient;
  WebSocket? _socket;
  StreamSubscription<dynamic>? _sub;
  final List<Object> _pendingSends = <Object>[];
  int _readyState = 0; // 0=CONNECTING, 1=OPEN, 2=CLOSING, 3=CLOSED
  bool _closeRequested = false;
  bool _closeNotified = false;
  int _pendingCloseCode = 1000;
  String _pendingCloseReason = '';

  int get readyState => _readyState;

  void _abortConnectingClient() {
    final client = _connectingClient;
    _connectingClient = null;
    if (client != null) {
      try {
        client.close(force: true);
      } catch (_) {}
    }
  }

  void _notifyClosed(int code, String reason) {
    if (_closeNotified) return;
    _closeNotified = true;
    _readyState = 3;
    onClose?.call(code, reason);
  }

  Future<void> _open(
    String url,
    List<String>? protocols, {
    MiniAppHostResolver? hostResolver,
    required Duration connectTimeout,
    HttpClient Function()? httpClientFactory,
    MiniAppWebSocketConnector? webSocketConnector,
  }) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        (uri.scheme != 'ws' && uri.scheme != 'wss') ||
        uri.host.trim().isEmpty) {
      onError?.call('仅支持 ws:// 或 wss:// WebSocket 地址: $url');
      _notifyClosed(1006, 'invalid_url');
      return;
    }
    final effectiveTimeout =
        connectTimeout.isNegative ? Duration.zero : connectTimeout;
    final stopwatch = Stopwatch()..start();
    Duration remainingBudget() {
      final left = effectiveTimeout - stopwatch.elapsed;
      if (left <= Duration.zero) {
        throw TimeoutException(
          'WebSocket 连接超时 (${effectiveTimeout.inMilliseconds}ms)',
          effectiveTimeout,
        );
      }
      return left;
    }

    try {
      // Syntactic SSRF check (blocks link-local / cloud metadata addresses)
      validateMiniAppInitialTarget(
        targetUri: uri,
        blockLoopback: false,
        targetLabel: 'WebSocket 连接',
      );
      // DNS-level SSRF check (fail-closed)
      final pinnedAddresses = await _validateMiniAppHostWithDnsFailClosed(
        targetUri: uri,
        remainingBudget: remainingBudget,
        targetLabel: 'WebSocket 连接',
        hostResolver: hostResolver,
        validateResolved: (resolved) {
          validateMiniAppInitialTarget(
            targetUri: uri,
            blockLoopback: false,
            resolvedTargetAddresses: resolved,
            targetLabel: 'WebSocket 连接',
          );
        },
      );
      if (_closeRequested) {
        _notifyClosed(_pendingCloseCode, _pendingCloseReason);
        return;
      }

      final budget = remainingBudget();
      final pinnedHosts = <String, List<InternetAddress>>{
        normalizeMiniAppHostLiteral(uri.host): pinnedAddresses,
      };
      final client = httpClientFactory != null
          ? httpClientFactory()
          : _createPinnedMiniAppHttpClient(pinnedHosts);
      client.connectionTimeout = budget;
      _connectingClient = client;

      var handshakeAbandoned = false;
      var closedEarlyWs = false;
      void closeEarlyWsSafely(WebSocket socket) {
        if (closedEarlyWs) return;
        closedEarlyWs = true;
        unawaited(
          socket
              .close(_pendingCloseCode, _pendingCloseReason)
              .timeout(const Duration(seconds: 2))
              .catchError((_) {}),
        );
      }

      final connector = webSocketConnector ?? WebSocket.connect;
      final connectFuture = connector(
        uri.toString(),
        protocols: protocols,
        customClient: client,
      );

      // Late-completion guard: if connectFuture completes after a timeout or
      // early close(), immediately close the returned WebSocket and release
      // the HttpClient so sockets and memory never leak.
      unawaited(
        connectFuture.then<void>(
          (WebSocket lateWs) {
            if (handshakeAbandoned || _closeRequested) {
              _abortConnectingClient();
              try {
                client.close(force: true);
              } catch (_) {}
              closeEarlyWsSafely(lateWs);
            }
          },
          onError: (Object _, StackTrace __) {
            // Active errors are handled by the awaiting try/catch below;
            // late errors after timeout/close() are intentionally absorbed.
          },
        ),
      );

      final WebSocket ws;
      try {
        ws = await connectFuture.timeout(budget);
      } catch (_) {
        handshakeAbandoned = true;
        _abortConnectingClient();
        rethrow;
      }

      if (_closeRequested) {
        handshakeAbandoned = true;
        _abortConnectingClient();
        closeEarlyWsSafely(ws);
        _notifyClosed(_pendingCloseCode, _pendingCloseReason);
        return;
      }

      _connectingClient = null;
      try {
        client.close();
      } catch (_) {}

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
          _notifyClosed(ws.closeCode ?? 1000, ws.closeReason ?? '');
        },
      );
    } catch (e) {
      _abortConnectingClient();
      if (!_closeRequested) {
        onError?.call(e.toString());
        _notifyClosed(1006, e.toString());
      } else {
        _notifyClosed(_pendingCloseCode, _pendingCloseReason);
      }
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
    _abortConnectingClient();
    final ws = _socket;
    if (ws != null) {
      unawaited(
        ws
            .close(code, reason)
            .timeout(const Duration(seconds: 2))
            .catchError((_) {})
            .whenComplete(() {
          unawaited(_sub?.cancel());
          _notifyClosed(code, reason);
        }),
      );
    } else {
      unawaited(_sub?.cancel());
      _notifyClosed(code, reason);
    }
  }
}

final RegExp _kMiniAppSshHostAllowlist = RegExp(r'^[A-Za-z0-9._:\[\]-]+$');
final RegExp _kMiniAppSshUserAllowlist = RegExp(r'^[A-Za-z0-9._-]+$');

/// Pure, testable validation & argument builder for `ssh` subprocess execution.
/// Rejects option/argument injection (leading `-`, whitespace, control chars,
/// invalid port, or `identityFile` outside [sandboxRoot]), pins
/// `PermitLocalCommand=no` and `ProxyCommand=none`, and terminates options with `--`.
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
      !_kMiniAppSshHostAllowlist.hasMatch(cleanHost)) {
    throw ArgumentError.value(host, 'host', 'SSH host 包含非法字符或前导连字符，已拦截');
  }
  final cleanUser = username.trim();
  if (cleanUser.isEmpty ||
      cleanUser.startsWith('-') ||
      !_kMiniAppSshUserAllowlist.hasMatch(cleanUser)) {
    throw ArgumentError.value(username, 'username', 'SSH username 包含非法字符或前导连字符，已拦截');
  }
  if (port < 1 || port > 65535) {
    throw ArgumentError.value(port, 'port', 'SSH port 必须在 1..65535 范围内');
  }
  if (command.contains('\u0000')) {
    throw ArgumentError.value(command, 'command', 'SSH command 包含非法空字节');
  }

  String? safeIdentity;
  if (identityFile != null && identityFile.trim().isNotEmpty) {
    final cleanId = identityFile.trim();
    if (cleanId.startsWith('-') ||
        cleanId.contains('\u0000') ||
        RegExp(r'[\r\n]').hasMatch(cleanId)) {
      throw ArgumentError.value(identityFile, 'identityFile', 'SSH identityFile 路径非法');
    }
    final cleanRoot = sandboxRoot?.trim() ?? '';
    if (cleanRoot.isEmpty) {
      throw ArgumentError.value(
        sandboxRoot,
        'sandboxRoot',
        '使用 SSH identityFile 时必须提供有效的 sandboxRoot 沙盒目录',
      );
    }
    final resolvedId = _resolveExistingFileInsideSandboxSync(cleanId, cleanRoot);
    if (resolvedId == null || resolvedId.startsWith('-')) {
      throw ArgumentError.value(
        identityFile,
        'identityFile',
        'SSH identityFile 必须严格位于小程序沙盒目录内且不可通过符号链接越界',
      );
    }
    safeIdentity = resolvedId;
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
    if (safeIdentity != null) ...['-i', safeIdentity],
    '--',
    '$cleanUser@$cleanHost',
    command,
  ];
}

/// Hard byte cap per stream (stdout / stderr) for SSH and bounded subprocess execution
/// to prevent remote output floods from causing client OOM.
const int kMiniAppSshMaxOutputBytes = 1024 * 1024; // 1 MiB per stream

/// Runs a subprocess with strict timeout termination (`SIGKILL`) and bounded
/// stdout/stderr collection to prevent orphan processes and unbounded memory growth.
Future<({bool ok, int exitCode, String stdout, String stderr, bool timedOut, bool truncated})>
miniAppRunBoundedProcess(
  String executable,
  List<String> arguments, {
  Duration timeout = const Duration(seconds: 20),
  int maxOutputBytes = kMiniAppSshMaxOutputBytes,
}) async {
  final effectiveMaxBytes = maxOutputBytes < 1 ? 1 : maxOutputBytes;
  final effectiveTimeout = timeout.isNegative ? Duration.zero : timeout;

  Process? process;
  StreamSubscription<List<int>>? stdoutSub;
  StreamSubscription<List<int>>? stderrSub;
  Timer? timer;

  try {
    process = await Process.start(executable, arguments);
    // Non-interactive execution: close stdin immediately so child never blocks on input.
    unawaited(process.stdin.close().catchError((_) {}));

    final stdoutBuilder = BytesBuilder(copy: false);
    final stderrBuilder = BytesBuilder(copy: false);
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();
    var timedOut = false;
    var stdoutTruncated = false;
    var stderrTruncated = false;
    var killed = false;

    void killProcess() {
      if (killed) return;
      killed = true;
      try {
        process?.kill(ProcessSignal.sigkill);
      } catch (_) {}
    }

    void completeSafely(Completer<void> c) {
      if (!c.isCompleted) c.complete();
    }

    stdoutSub = process.stdout.listen(
      (chunk) {
        if (stdoutTruncated) return;
        final remaining = effectiveMaxBytes - stdoutBuilder.length;
        if (remaining <= 0) {
          stdoutTruncated = true;
          killProcess();
          completeSafely(stdoutDone);
          unawaited(stdoutSub?.cancel());
          return;
        }
        if (chunk.length > remaining) {
          stdoutBuilder.add(chunk.sublist(0, remaining));
          stdoutTruncated = true;
          killProcess();
          completeSafely(stdoutDone);
          unawaited(stdoutSub?.cancel());
        } else {
          stdoutBuilder.add(chunk);
        }
      },
      onError: (_) => completeSafely(stdoutDone),
      onDone: () => completeSafely(stdoutDone),
      cancelOnError: true,
    );

    stderrSub = process.stderr.listen(
      (chunk) {
        if (stderrTruncated) return;
        final remaining = effectiveMaxBytes - stderrBuilder.length;
        if (remaining <= 0) {
          stderrTruncated = true;
          killProcess();
          completeSafely(stderrDone);
          unawaited(stderrSub?.cancel());
          return;
        }
        if (chunk.length > remaining) {
          stderrBuilder.add(chunk.sublist(0, remaining));
          stderrTruncated = true;
          killProcess();
          completeSafely(stderrDone);
          unawaited(stderrSub?.cancel());
        } else {
          stderrBuilder.add(chunk);
        }
      },
      onError: (_) => completeSafely(stderrDone),
      onDone: () => completeSafely(stderrDone),
      cancelOnError: true,
    );

    timer = Timer(effectiveTimeout, () {
      timedOut = true;
      killProcess();
      completeSafely(stdoutDone);
      completeSafely(stderrDone);
    });

    final exitCode = await process.exitCode.timeout(
      effectiveTimeout + const Duration(seconds: 2),
      onTimeout: () {
        timedOut = true;
        killProcess();
        return -1;
      },
    );

    if (!timedOut && !stdoutTruncated && !stderrTruncated) {
      await Future.wait<void>([stdoutDone.future, stderrDone.future]).timeout(
        const Duration(seconds: 2),
        onTimeout: () => const <void>[],
      );
    }

    final truncated = stdoutTruncated || stderrTruncated;
    final outText = utf8.decode(stdoutBuilder.takeBytes(), allowMalformed: true);
    var errText = utf8.decode(stderrBuilder.takeBytes(), allowMalformed: true);

    if (timedOut) {
      const notice = '命令执行超时（已强杀子进程）';
      errText = errText.isEmpty ? notice : '$errText\n$notice';
      return (
        ok: false,
        exitCode: -1,
        stdout: outText,
        stderr: errText,
        timedOut: true,
        truncated: truncated,
      );
    }
    if (truncated) {
      final notice = '命令输出超过安全上限（$effectiveMaxBytes bytes），已截断并终止子进程';
      errText = errText.isEmpty ? notice : '$errText\n$notice';
      return (
        ok: false,
        exitCode: exitCode == 0 ? -1 : exitCode,
        stdout: outText,
        stderr: errText,
        timedOut: false,
        truncated: true,
      );
    }
    return (
      ok: exitCode == 0,
      exitCode: exitCode,
      stdout: outText,
      stderr: errText,
      timedOut: false,
      truncated: false,
    );
  } catch (e) {
    try {
      process?.kill(ProcessSignal.sigkill);
    } catch (_) {}
    return (
      ok: false,
      exitCode: -1,
      stdout: '',
      stderr: e.toString(),
      timedOut: false,
      truncated: false,
    );
  } finally {
    timer?.cancel();
    unawaited(stdoutSub?.cancel());
    unawaited(stderrSub?.cancel());
  }
}

/// Runs a non-interactive key-authenticated SSH command on desktop platforms (macOS/Linux/Windows).
Future<({bool ok, int exitCode, String stdout, String stderr})> miniAppRunSshCommand({
  required String host,
  int port = 22,
  required String username,
  required String command,
  String? identityFile,
  String? sandboxRoot,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final List<String> args;
  try {
    args = buildValidatedMiniAppSshArgs(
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
  if (!(Platform.isMacOS || Platform.isLinux || Platform.isWindows)) {
    return (
      ok: false,
      exitCode: -1,
      stdout: '',
      stderr: '移动端沙盒不支持本地 ssh 子进程，请改用 GrassBag.host 宿主机或主控端通道执行远程命令',
    );
  }
  final res = await miniAppRunBoundedProcess(
    'ssh',
    args,
    timeout: timeout,
    maxOutputBytes: kMiniAppSshMaxOutputBytes,
  );
  return (
    ok: res.ok,
    exitCode: res.exitCode,
    stdout: res.stdout,
    stderr: res.stderr,
  );
}

/// Whether the current platform supports writing local Skill files to disk.
bool get miniAppSupportsLocalSkillInstall =>
    Platform.isMacOS || Platform.isLinux || Platform.isWindows;

/// Returns a read-only view of the host process environment on `dart:io` platforms.
Map<String, String> miniAppPlatformEnvironment() => Platform.environment;

List<String>? _collectAbsolutePathPrefixes(String normalizedPath) {
  if (normalizedPath.startsWith('//')) {
    final parts = normalizedPath
        .substring(2)
        .split('/')
        .where((s) => s.isNotEmpty)
        .toList();
    if (parts.length < 2) return null;
    if (parts.any((s) => s == '..')) return null;
    var acc = '//${parts[0]}/${parts[1]}';
    final prefixes = <String>[acc];
    for (var i = 2; i < parts.length; i++) {
      acc = '$acc/${parts[i]}';
      prefixes.add(acc);
    }
    return prefixes;
  }

  if (RegExp(r'^[A-Za-z]:(/|$)').hasMatch(normalizedPath)) {
    final root = '${normalizedPath.substring(0, 2)}/';
    final rest = normalizedPath.length > 3
        ? normalizedPath
            .substring(3)
            .split('/')
            .where((s) => s.isNotEmpty)
            .toList()
        : const <String>[];
    if (rest.any((s) => s == '..')) return null;
    final prefixes = <String>[root];
    var acc = normalizedPath.substring(0, 2);
    for (final seg in rest) {
      acc = '$acc/$seg';
      prefixes.add(acc);
    }
    return prefixes;
  }

  if (normalizedPath.startsWith('/')) {
    final parts = normalizedPath
        .substring(1)
        .split('/')
        .where((s) => s.isNotEmpty)
        .toList();
    if (parts.any((s) => s == '..')) return null;
    if (parts.isEmpty) return const <String>['/'];
    final prefixes = <String>[];
    var acc = '';
    for (final seg in parts) {
      acc = '$acc/$seg';
      prefixes.add(acc);
    }
    return prefixes;
  }

  return null;
}

bool _isAllowedMacOsSystemSymlinkAncestor(String prefix) {
  if (!Platform.isMacOS) return false;
  if (prefix != '/var' && prefix != '/tmp') return false;
  try {
    final resolved = _stripTrailingSlash(
      _normalizeSlashes(Directory(prefix).resolveSymbolicLinksSync()),
    );
    return resolved == '/private$prefix';
  } catch (_) {
    return false;
  }
}

String? _validateLocalSkillBaseDirChain(String rawBaseDir) {
  if (rawBaseDir.contains('\u0000')) {
    return '安全策略拦截：本地技能目录路径包含非法 NUL 字符';
  }
  final trimmed = rawBaseDir.trim();
  if (trimmed.isEmpty || !_isAbsoluteFsPath(trimmed)) {
    return '安全策略拦截：本地技能目录必须为非空绝对路径';
  }
  final normalized = _stripTrailingSlash(_normalizeSlashes(trimmed));
  final prefixes = _collectAbsolutePathPrefixes(normalized);
  if (prefixes == null || prefixes.isEmpty) {
    return '安全策略拦截：本地技能目录路径非法或包含上级目录穿越';
  }

  for (var i = 0; i < prefixes.length; i++) {
    final prefix = prefixes[i];
    final isBaseDirSelf = i == prefixes.length - 1;
    final type = FileSystemEntity.typeSync(prefix, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      break;
    }
    if (type == FileSystemEntityType.link) {
      if (!isBaseDirSelf && _isAllowedMacOsSystemSymlinkAncestor(prefix)) {
        continue;
      }
      return '安全策略拦截：拒绝通过符号链接目录或符号链接父路径写入本地技能 ($prefix)';
    }
    if (type != FileSystemEntityType.directory) {
      return '安全策略拦截：本地技能目录或其父路径不是有效目录 ($prefix)';
    }
  }
  return null;
}

/// Kernel-agnostic local Skill installer writing `<baseDir>/skills/<skillName>/SKILL.md`
/// with strict symlink traversal protection and atomic temp-file replacement.
Future<({bool ok, String path, String? error})> miniAppInstallLocalSkill({
  required String baseDir,
  required String skillName,
  required String markdown,
}) async {
  if (!miniAppSupportsLocalSkillInstall) {
    return (
      ok: false,
      path: '',
      error: '移动端由内置 Skill 引擎直接注入，无需写入桌面服务核心本地技能目录',
    );
  }
  if (skillName.contains('\u0000')) {
    return (ok: false, path: '', error: 'Skill 名称包含非法 NUL 字符');
  }
  final cleanName = skillName.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
  if (cleanName.isEmpty) {
    return (ok: false, path: '', error: 'Skill 名称无效');
  }

  final baseDirError = _validateLocalSkillBaseDirChain(baseDir);
  if (baseDirError != null) {
    return (ok: false, path: '', error: baseDirError);
  }

  File? tempFile;
  try {
    final normalizedBaseDir =
        _stripTrailingSlash(_normalizeSlashes(baseDir.trim()));
    final baseDirType =
        FileSystemEntity.typeSync(normalizedBaseDir, followLinks: false);
    if (baseDirType == FileSystemEntityType.link) {
      return (ok: false, path: '', error: '安全策略拦截：拒绝将符号链接作为本地技能根目录');
    }
    if (baseDirType == FileSystemEntityType.notFound) {
      await Directory(normalizedBaseDir).create(recursive: true);
    } else if (baseDirType != FileSystemEntityType.directory) {
      return (ok: false, path: '', error: '安全策略拦截：本地技能根目录不是有效目录');
    }
    if (FileSystemEntity.typeSync(normalizedBaseDir, followLinks: false) !=
        FileSystemEntityType.directory) {
      return (ok: false, path: '', error: '安全策略拦截：本地技能根目录校验失败');
    }

    final canonicalBaseDir = _stripTrailingSlash(
      _normalizeSlashes(Directory(normalizedBaseDir).resolveSymbolicLinksSync()),
    );

    final skillsDirPath = '$canonicalBaseDir/skills';
    final skillsType =
        FileSystemEntity.typeSync(skillsDirPath, followLinks: false);
    if (skillsType == FileSystemEntityType.link) {
      return (ok: false, path: '', error: '安全策略拦截：拒绝通过符号链接写入 skills 目录');
    }
    if (skillsType == FileSystemEntityType.notFound) {
      await Directory(skillsDirPath).create();
    } else if (skillsType != FileSystemEntityType.directory) {
      return (ok: false, path: '', error: '安全策略拦截：skills 路径不是有效目录');
    }
    if (FileSystemEntity.typeSync(skillsDirPath, followLinks: false) !=
        FileSystemEntityType.directory) {
      return (ok: false, path: '', error: '安全策略拦截：skills 目录符号链接校验失败');
    }
    final canonicalSkillsDir = _stripTrailingSlash(
      _normalizeSlashes(Directory(skillsDirPath).resolveSymbolicLinksSync()),
    );
    if (!_isWithinCanonicalRoot(canonicalSkillsDir, canonicalBaseDir) ||
        canonicalSkillsDir == canonicalBaseDir) {
      return (ok: false, path: '', error: '安全策略拦截：skills 目录逃逸出规范化根目录');
    }

    final targetDirPath = '$canonicalSkillsDir/$cleanName';
    final targetDirType =
        FileSystemEntity.typeSync(targetDirPath, followLinks: false);
    if (targetDirType == FileSystemEntityType.link) {
      return (ok: false, path: '', error: '安全策略拦截：拒绝通过符号链接写入技能目录');
    }
    if (targetDirType == FileSystemEntityType.notFound) {
      await Directory(targetDirPath).create();
    } else if (targetDirType != FileSystemEntityType.directory) {
      return (ok: false, path: '', error: '安全策略拦截：目标技能路径不是有效目录');
    }
    if (FileSystemEntity.typeSync(targetDirPath, followLinks: false) !=
        FileSystemEntityType.directory) {
      return (ok: false, path: '', error: '安全策略拦截：目标技能目录符号链接校验失败');
    }
    final canonicalTargetDir = _stripTrailingSlash(
      _normalizeSlashes(Directory(targetDirPath).resolveSymbolicLinksSync()),
    );
    if (!_isWithinCanonicalRoot(canonicalTargetDir, canonicalBaseDir) ||
        !_isWithinCanonicalRoot(canonicalTargetDir, canonicalSkillsDir) ||
        canonicalTargetDir == canonicalSkillsDir) {
      return (ok: false, path: '', error: '安全策略拦截：目标技能目录逃逸出规范化根目录');
    }

    final targetFilePath = '$canonicalTargetDir/SKILL.md';
    final initialFileType =
        FileSystemEntity.typeSync(targetFilePath, followLinks: false);
    if (initialFileType == FileSystemEntityType.link) {
      return (ok: false, path: '', error: '安全策略拦截：拒绝覆盖符号链接目标 SKILL.md');
    }
    if (initialFileType != FileSystemEntityType.notFound &&
        initialFileType != FileSystemEntityType.file) {
      return (ok: false, path: '', error: '安全策略拦截：目标 SKILL.md 不是普通文件');
    }

    final random = Random.secure();
    final token = List<int>.generate(12, (_) => random.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final tempFilePath = '$canonicalTargetDir/.SKILL.md.$pid.$token.tmp';
    if (FileSystemEntity.typeSync(tempFilePath, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return (ok: false, path: '', error: '安全策略拦截：临时文件冲突');
    }

    tempFile = File(tempFilePath);
    await tempFile.writeAsString(markdown, flush: true);

    if (FileSystemEntity.typeSync(tempFilePath, followLinks: false) !=
        FileSystemEntityType.file) {
      throw StateError('安全策略拦截：临时文件状态异常');
    }
    if (FileSystemEntity.typeSync(skillsDirPath, followLinks: false) !=
            FileSystemEntityType.directory ||
        FileSystemEntity.typeSync(targetDirPath, followLinks: false) !=
            FileSystemEntityType.directory) {
      throw StateError('安全策略拦截：写入期间目录变为符号链接或失效');
    }
    final preRenameFileType =
        FileSystemEntity.typeSync(targetFilePath, followLinks: false);
    if (preRenameFileType == FileSystemEntityType.link) {
      throw StateError('安全策略拦截：拒绝原子替换符号链接目标 SKILL.md');
    }
    if (preRenameFileType != FileSystemEntityType.notFound &&
        preRenameFileType != FileSystemEntityType.file) {
      throw StateError('安全策略拦截：目标 SKILL.md 不是普通文件');
    }
    final verifiedTargetDir = _stripTrailingSlash(
      _normalizeSlashes(Directory(targetDirPath).resolveSymbolicLinksSync()),
    );
    if (!_isWithinCanonicalRoot(verifiedTargetDir, canonicalBaseDir)) {
      throw StateError('安全策略拦截：目标技能目录在提交前逃逸出规范化根目录');
    }

    await tempFile.rename(targetFilePath);
    tempFile = null;
    return (ok: true, path: targetFilePath, error: null);
  } catch (e) {
    if (tempFile != null) {
      try {
        if (FileSystemEntity.typeSync(tempFile.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await tempFile.delete();
        }
      } catch (_) {}
    }
    return (ok: false, path: '', error: e.toString());
  }
}

/// Kernel-agnostic local Skill installer that resolves the local runtime base
/// directory via [kernel] (or an explicit [baseDirOverride] / [resolveBaseDir])
/// and delegates to [miniAppInstallLocalSkill].
Future<({bool ok, String path, String? error})> miniAppInstallLocalKernelSkill({
  AgentKernelPort? kernel,
  required String skillName,
  required String markdown,
  Map<String, String>? environment,
  String? baseDirOverride,
  String? Function({Map<String, String>? environment})? resolveBaseDir,
}) async {
  if (!miniAppSupportsLocalSkillInstall) {
    return miniAppInstallLocalSkill(
      baseDir: '',
      skillName: skillName,
      markdown: markdown,
    );
  }
  final effectiveEnv = environment ?? Platform.environment;
  final String? baseDir;
  if (baseDirOverride != null) {
    baseDir = baseDirOverride;
  } else if (resolveBaseDir != null) {
    baseDir = resolveBaseDir(environment: effectiveEnv);
  } else if (kernel != null) {
    baseDir = kernel.resolveLocalBaseDir(environment: effectiveEnv);
  } else {
    baseDir = null;
  }
  if (baseDir == null) {
    return (
      ok: false,
      path: '',
      error: '无法定位本机服务核心目录（服务核心数据目录或 HOME 环境变量未设置或非法）',
    );
  }
  return miniAppInstallLocalSkill(
    baseDir: baseDir,
    skillName: skillName,
    markdown: markdown,
  );
}

/// Backward-compatible wrapper delegating to [miniAppInstallLocalKernelSkill].
///
/// Callers must pass [kernel], [baseDirOverride], or [resolveBaseDir] so this
/// layer remains decoupled from any concrete kernel implementation.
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
