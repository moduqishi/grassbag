import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'agent_kernel_client.dart';
import 'models.dart';
import 'raw_ws.dart';
import 'reconnect_backoff.dart';
import 'reload_response.dart';
import 'vanilla_mux.dart';

/// Low-level HTTP transport supporting both TCP HTTP/HTTPS and `0600` Unix Domain Sockets,
/// with automatic DSH session cookie exchange, cookie persistence callback, and Bearer token injection.
class GbridgeHttpTransport {
  GbridgeHttpTransport(
    this.endpoint, {
    Duration? timeout,
    bool allowBadCertificates = false,
    void Function(String cookieHeader)? onCookieUpdated,
  })  : timeout = timeout ?? const Duration(seconds: 25),
        _allowBadCertificates = allowBadCertificates,
        _onCookieUpdated = onCookieUpdated,
        _cookieHeader = endpoint.cookie,
        _activePairCode = endpoint.pairCode {
    _client = _createHttpClient(endpoint, allowBadCertificates: allowBadCertificates);
  }

  final HostEndpoint endpoint;
  final Duration timeout;
  final bool _allowBadCertificates;
  void Function(String cookieHeader)? _onCookieUpdated;
  late HttpClient _client;
  String? _cookieHeader;
  String? _activePairCode;
  Future<bool>? _authExchangeFuture;
  bool _authExchangeAttempted = false;
  bool _closed = false;

  String? get cookieHeader => _cookieHeader;
  String? get activePairCode => _activePairCode;
  void Function(String cookieHeader)? get onCookieUpdated => _onCookieUpdated;

  void setOnCookieUpdated(void Function(String cookieHeader)? callback) {
    _onCookieUpdated = callback;
  }

  /// Clear one-time QR pairing session code once paired so future cookie renewals or WS
  /// reconnects never fail with `401 pairing_code_expired` after the QR code rotates.
  void clearPairCode() {
    _activePairCode = null;
  }

  /// Reset pooled HTTP keep-alive sockets (e.g. after Android Wi-Fi <-> 5G switch)
  /// so subsequent RPCs never hang 25s on dead sockets from a vanished interface.
  void resetConnectionPool() {
    if (_closed) return;
    final old = _client;
    _client = _createHttpClient(endpoint, allowBadCertificates: _allowBadCertificates);
    try {
      old.close(force: true);
    } catch (_) {}
  }

  void setCookieHeader(String? cookie) {
    final trimmed = cookie?.trim();
    _cookieHeader = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    _authExchangeAttempted = false;
    if (_cookieHeader != null) {
      _onCookieUpdated?.call(_cookieHeader!);
    }
  }

  static final RegExp _kHexDigitsPattern = RegExp(r'^[0-9a-f]+$');
  static final RegExp _kOctalDigitsPattern = RegExp(r'^[0-7]+$');
  static final RegExp _kDecimalDigitsPattern = RegExp(r'^[0-9]+$');

  @visibleForTesting
  static bool isLoopbackHost(String host) => _isLoopbackHost(host);

  static bool _isLoopbackHost(String host) {
    final trimmed = host.trim().toLowerCase();
    if (trimmed.isEmpty) return false;
    final hasBrackets = trimmed.startsWith('[') || trimmed.endsWith(']');
    if (hasBrackets &&
        !(trimmed.startsWith('[') &&
            trimmed.endsWith(']') &&
            trimmed.length > 2)) {
      return false;
    }
    var normalized = hasBrackets
        ? trimmed.substring(1, trimmed.length - 1).trim()
        : trimmed;
    while (normalized.endsWith('.')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    if (normalized.isEmpty) return false;

    if (!hasBrackets) {
      if (normalized == 'localhost' ||
          (normalized.endsWith('.localhost') &&
              normalized.length > '.localhost'.length &&
              !normalized.startsWith('.')) ||
          normalized == 'ip6-localhost' ||
          normalized == 'ip6-loopback') {
        return true;
      }
      final ipv4 = _tryParseLegacyIpv4(normalized);
      if (ipv4 != null) {
        return _isLoopbackOrUnspecifiedIpv4Bytes(ipv4);
      }
    }

    if (hasBrackets || normalized.contains(':')) {
      final zoneIdx = normalized.indexOf('%');
      final addrCandidate =
          zoneIdx == -1 ? normalized : normalized.substring(0, zoneIdx);
      if (addrCandidate.isEmpty) return false;
      final List<int> ipv6;
      try {
        ipv6 = Uri.parseIPv6Address(addrCandidate);
      } on FormatException {
        return false;
      }
      if (ipv6.length != 16) return false;
      return _isLoopbackOrUnspecifiedIpv6Bytes(ipv6);
    }

    return false;
  }

  static Uint8List? _tryParseLegacyIpv4(String normalized) {
    if (normalized.isEmpty) return null;
    final parts = normalized.split('.');
    if (parts.isEmpty || parts.length > 4) return null;
    final values = <int>[];
    for (final part in parts) {
      if (part.isEmpty) return null;
      int? parsed;
      if (part.startsWith('0x')) {
        if (part.length <= 2) return null;
        final hex = part.substring(2);
        if (!_kHexDigitsPattern.hasMatch(hex)) return null;
        parsed = int.tryParse(hex, radix: 16);
      } else if (part.length > 1 && part.startsWith('0')) {
        if (!_kOctalDigitsPattern.hasMatch(part)) return null;
        parsed = int.tryParse(part, radix: 8);
      } else {
        if (!_kDecimalDigitsPattern.hasMatch(part)) return null;
        parsed = int.tryParse(part, radix: 10);
      }
      if (parsed == null || parsed < 0) return null;
      values.add(parsed);
    }
    for (var i = 0; i < values.length - 1; i++) {
      if (values[i] > 255) return null;
    }
    switch (values.length) {
      case 1:
        final v = values[0];
        if (v > 0xFFFFFFFF) return null;
        return Uint8List.fromList(<int>[
          (v >>> 24) & 0xFF,
          (v >>> 16) & 0xFF,
          (v >>> 8) & 0xFF,
          v & 0xFF,
        ]);
      case 2:
        final last = values[1];
        if (last > 0xFFFFFF) return null;
        return Uint8List.fromList(<int>[
          values[0],
          (last >>> 16) & 0xFF,
          (last >>> 8) & 0xFF,
          last & 0xFF,
        ]);
      case 3:
        final last = values[2];
        if (last > 0xFFFF) return null;
        return Uint8List.fromList(<int>[
          values[0],
          values[1],
          (last >>> 8) & 0xFF,
          last & 0xFF,
        ]);
      case 4:
        final last = values[3];
        if (last > 0xFF) return null;
        return Uint8List.fromList(<int>[
          values[0],
          values[1],
          values[2],
          last,
        ]);
      default:
        return null;
    }
  }

  static bool _isLoopbackOrUnspecifiedIpv4Bytes(List<int> bytes) =>
      bytes.length == 4 && (bytes[0] == 127 || bytes[0] == 0);

  static bool _isLoopbackOrUnspecifiedIpv6Bytes(List<int> raw) {
    if (raw.length != 16) return false;

    var first8Zero = true;
    for (var i = 0; i < 8; i++) {
      if (raw[i] != 0) {
        first8Zero = false;
        break;
      }
    }
    if (first8Zero) {
      if (raw[8] == 0 && raw[9] == 0) {
        // IPv6 loopback (::1), unspecified (::), and IPv4-compatible (::/96)
        if (raw[10] == 0 && raw[11] == 0) {
          if (raw[12] == 0 && raw[13] == 0 && raw[14] == 0 && raw[15] <= 1) {
            return true;
          }
          return _isLoopbackOrUnspecifiedIpv4Bytes(raw.sublist(12, 16));
        }
        // IPv4-mapped IPv6 (::ffff:0:0/96, RFC 4291)
        if (raw[10] == 0xFF && raw[11] == 0xFF) {
          return _isLoopbackOrUnspecifiedIpv4Bytes(raw.sublist(12, 16));
        }
      }
      // IPv4-translated IPv6 (::ffff:0:0:0/96, RFC 2765 / SIIT)
      if (raw[8] == 0xFF && raw[9] == 0xFF && raw[10] == 0 && raw[11] == 0) {
        return _isLoopbackOrUnspecifiedIpv4Bytes(raw.sublist(12, 16));
      }
    }

    // NAT64 well-known prefix (64:ff9b::/96, RFC 6052) and local-use prefix (64:ff9b:1::/48, RFC 8215)
    if (raw[0] == 0x00 && raw[1] == 0x64 && raw[2] == 0xFF && raw[3] == 0x9B) {
      if (raw[4] == 0x00 && raw[5] == 0x01) {
        return _isLoopbackOrUnspecifiedIpv4Bytes(raw.sublist(12, 16));
      }
      var midZero = true;
      for (var i = 4; i < 12; i++) {
        if (raw[i] != 0) {
          midZero = false;
          break;
        }
      }
      if (midZero) {
        return _isLoopbackOrUnspecifiedIpv4Bytes(raw.sublist(12, 16));
      }
    }

    return false;
  }

  static HttpClient _createHttpClient(
    HostEndpoint endpoint, {
    bool allowBadCertificates = false,
  }) {
    final client = HttpClient();
    // Keep client idle timeout strictly below stock Node.js's 5s default `keepAliveTimeout`
    // so pooled sockets close cleanly from the client side instead of racing server EOF!
    client.idleTimeout = const Duration(seconds: 4);
    client.connectionTimeout = endpoint.isUnixSocket
        ? const Duration(seconds: 5)
        : const Duration(seconds: 12);
    client.maxConnectionsPerHost = endpoint.isUnixSocket ? 8 : 6;
    final baseUri = endpoint.baseUri;
    if (allowBadCertificates && !endpoint.isUnixSocket && baseUri != null) {
      final targetHost = baseUri.host.toLowerCase();
      final targetPort = baseUri.hasPort
          ? baseUri.port
          : (baseUri.scheme == 'https' ? 443 : 80);
      client.badCertificateCallback = (_, host, port) =>
          host.toLowerCase() == targetHost && port == targetPort;
    }
    if (endpoint.isUnixSocket || (baseUri != null && _isLoopbackHost(baseUri.host))) {
      // Never route Unix Domain Socket or loopback TCP (`localhost`, `127.0.0.0/8`, `::1`, ...)
      // traffic through env/system proxies so Bearer tokens and `dsh-auth-*` cookies never leak.
      client.findProxy = (_) => 'DIRECT';
    }
    if (endpoint.isUnixSocket) {
      final addr = InternetAddress(
        endpoint.unixSocketPath!,
        type: InternetAddressType.unix,
      );
      client.connectionFactory = (Uri uri, String? proxyHost, int? proxyPort) {
        return Socket.startConnect(addr, 0);
      };
    }
    return client;
  }

  /// Build headers required for both HTTP requests and WebSocket upgrades.
  Map<String, String> buildAuthHeaders() {
    final headers = <String, String>{};
    if (_cookieHeader != null && _cookieHeader!.isNotEmpty) {
      headers[HttpHeaders.cookieHeader] = _cookieHeader!;
    }
    // Always include Bearer token when configured so unrelated reverse-proxy Set-Cookie headers
    // never suppress token auth (and UDS/gbridge Bearer auth always succeeds).
    if (endpoint.token != null && endpoint.token!.isNotEmpty) {
      headers[HttpHeaders.authorizationHeader] = 'Bearer ${endpoint.token}';
    }
    return headers;
  }

  /// Exchange a DSH web query token (`?token=...`) for the host's 30-day `dsh-auth-*` cookie.
  /// Tries `GET /?token=...` first (mints persistent `v1` browser cookie that survives `dsh web`
  /// restarts for 30 days), falling back to `GET /connect?token=...&interactions=answer`.
  /// No-op on Unix Domain Socket endpoints which authenticate directly via Bearer token.
  Future<bool> exchangeAuthToken([String? tokenOverride]) {
    if (endpoint.isUnixSocket) return Future.value(true);
    final token = tokenOverride ?? endpoint.token;
    if (token == null || token.isEmpty) return Future.value(false);

    // Single-flight deduplication prevents parallel 401 retries from racing & clobbering fresh cookies.
    if (tokenOverride == null && _authExchangeFuture != null) {
      return _authExchangeFuture!;
    }

    Future<bool> run() async {
      final prevCookie = _cookieHeader;
      final deadline = DateTime.now().add(timeout);
      var sawAuthRejection = false;

      Duration remaining() {
        final rem = deadline.difference(DateTime.now());
        return rem > const Duration(milliseconds: 250) ? rem : const Duration(milliseconds: 250);
      }

      Future<bool> attempt(String path, Map<String, String> query) async {
        final uri = endpoint.resolveHttpUri(path, query);
        HttpClientRequest? req;
        try {
          req = await _openUrlWithTimeout('GET', uri, remaining());
          req.followRedirects = false;
          // Preserve any reverse-proxy / SSO cookies (e.g. Cloudflare Access, Authelia) during DSH token exchange.
          if (_cookieHeader != null && _cookieHeader!.isNotEmpty) {
            req.headers.set(HttpHeaders.cookieHeader, _cookieHeader!);
          }
          final res = await _closeRequestWithTimeout(req, remaining());
          final errHeader = res.headers.value('x-gbridge-error')?.trim();
          await _drainResponseWithTimeout(res, remaining());
          if (res.statusCode == 401 || res.statusCode == 403) {
            sawAuthRejection = true;
            if (errHeader != null && errHeader.isNotEmpty) {
              _lastAuthErrorCode = errHeader;
            }
            return false;
          }
          if (res.statusCode < 200 || res.statusCode >= 400) return false;
          final gotLiveCookie = _captureCookies(_safeCookies(res), res.headers[HttpHeaders.setCookieHeader]);
          return _cookieHeader != null && _cookieHeader!.isNotEmpty && gotLiveCookie;
        } catch (_) {
          try {
            req?.abort();
          } catch (_) {}
          return false;
        }
      }

      _lastAuthErrorCode = null;
      if (tokenOverride == null) {
        _authExchangeAttempted = true;
      }
      final pairCode = _activePairCode?.trim();
      final rootQuery = <String, String>{
        'token': token,
        if (pairCode != null && pairCode.isNotEmpty) 'p': pairCode,
      };
      if (await attempt('/', rootQuery)) {
        _lastAuthExchangeRejected = false;
        return true;
      }
      if (_cookieHeader != null && _cookieHeader!.isNotEmpty && _cookieHeader != prevCookie) {
        _lastAuthExchangeRejected = false;
        return true;
      }
      if (DateTime.now().isBefore(deadline)) {
        final connectQuery = <String, String>{
          'token': token,
          'interactions': 'answer',
          if (pairCode != null && pairCode.isNotEmpty) 'p': pairCode,
        };
        if (await attempt('/connect', connectQuery)) {
          _lastAuthExchangeRejected = false;
          return true;
        }
      }
      final changed = _cookieHeader != null && _cookieHeader!.isNotEmpty && _cookieHeader != prevCookie;
      _lastAuthExchangeRejected = !changed && sawAuthRejection;
      return changed;
    }

    final future = run();
    if (tokenOverride == null) {
      _authExchangeFuture = future;
      future.whenComplete(() {
        if (identical(_authExchangeFuture, future)) {
          _authExchangeFuture = null;
        }
      }).ignore();
    }
    return future;
  }

  bool _lastAuthExchangeRejected = false;
  String? _lastAuthErrorCode;

  /// Optional structured auth error code reported during token exchange (e.g. `gbridge/pairing_code_expired`).
  String? get lastAuthErrorCode => _lastAuthErrorCode;

  /// Evict only stale DSH/gbridge session cookies while preserving reverse-proxy / SSO cookies
  /// (e.g. Cloudflare Access, Authelia) so token re-exchange can still pass through the proxy.
  void evictDshAuthCookies() {
    final cur = _cookieHeader;
    if (cur == null || cur.isEmpty) return;
    final kept = <String>[];
    for (final part in cur.split(';')) {
      final trimmed = part.trim();
      if (trimmed.isEmpty) continue;
      final eq = trimmed.indexOf('=');
      final name = (eq > 0 ? trimmed.substring(0, eq) : trimmed).trim().toLowerCase();
      if (name.startsWith('dsh-auth') || name.startsWith('gbridge-lan-auth')) {
        continue;
      }
      kept.add(trimmed);
    }
    final next = kept.join('; ');
    _cookieHeader = next.isEmpty ? null : next;
    _authExchangeAttempted = false;
    onCookieUpdated?.call(next);
  }

  static bool _shouldRetry503(_RawHttpResponse res, String method) {
    if (res.statusCode != 503) return false;
    final bodyPreview = res.bytes.isEmpty
        ? ''
        : utf8.decode(res.bytes.length > 512 ? res.bytes.sublist(0, 512) : res.bytes, allowMalformed: true);
    final m = method.toUpperCase();
    final isIdempotent = m == 'GET' || m == 'HEAD';
    if (!isIdempotent) return isPreDispatchReload(bodyPreview);
    if (bodyPreview.contains('gbridge/reloading')) return true;
    if (bodyPreview.contains('gbridge/web_unavailable') ||
        bodyPreview.contains('gbridge/auth_unconfigured') ||
        bodyPreview.contains('gbridge/gateway_unavailable')) {
      return false;
    }
    return res.retryAfter != null;
  }

  Future<HttpClientRequest> _openUrlWithTimeout(String method, Uri uri, Duration budget) {
    final completer = Completer<HttpClientRequest>();
    var timedOut = false;
    final timer = Timer(budget, () {
      timedOut = true;
      if (!completer.isCompleted) {
        completer.completeError(TimeoutException('HTTP openUrl timed out', budget));
      }
    });
    _client.openUrl(method, uri).then(
      (req) {
        timer.cancel();
        if (timedOut || _closed) {
          try {
            req.abort();
          } catch (_) {}
          return;
        }
        if (!completer.isCompleted) completer.complete(req);
      },
      onError: (Object err, StackTrace st) {
        timer.cancel();
        if (!completer.isCompleted) completer.completeError(err, st);
      },
    );
    return completer.future;
  }

  Future<HttpClientResponse> _closeRequestWithTimeout(HttpClientRequest req, Duration budget) {
    final completer = Completer<HttpClientResponse>();
    var timedOut = false;
    final effectiveBudget = budget > const Duration(milliseconds: 50)
        ? budget
        : const Duration(milliseconds: 50);
    final timer = Timer(effectiveBudget, () {
      timedOut = true;
      try {
        req.abort();
      } catch (_) {}
      if (!completer.isCompleted) {
        completer.completeError(TimeoutException('HTTP response headers timed out', effectiveBudget));
      }
    });
    req.close().then(
      (res) {
        timer.cancel();
        if (timedOut || _closed) {
          // Cancel any late response stream so the socket never leaks back into limbo!
          try {
            unawaited(res.listen((_) {}).cancel().catchError((_) {}));
          } catch (_) {}
          return;
        }
        if (!completer.isCompleted) completer.complete(res);
      },
      onError: (Object err, StackTrace st) {
        timer.cancel();
        if (!completer.isCompleted) completer.completeError(err, st);
      },
    );
    return completer.future;
  }

  Future<void> _drainResponseWithTimeout(HttpClientResponse res, Duration budget) {
    final completer = Completer<void>();
    late StreamSubscription<List<int>> sub;
    final timer = Timer(budget, () {
      if (!completer.isCompleted) {
        completer.completeError(TimeoutException('HTTP drain timed out', budget));
      }
      unawaited(sub.cancel().catchError((_) {}));
    });
    sub = res.listen(
      (_) {},
      onError: (Object err, StackTrace st) {
        timer.cancel();
        if (!completer.isCompleted) completer.completeError(err, st);
      },
      onDone: () {
        timer.cancel();
        if (!completer.isCompleted) completer.complete();
      },
      cancelOnError: true,
    );
    return completer.future;
  }

  Future<WebSocket> _connectWsWithTimeout(Uri wsUri, Map<String, String> headers, Duration budget) {
    final completer = Completer<WebSocket>();
    var timedOut = false;
    final timer = Timer(budget, () {
      timedOut = true;
      if (!completer.isCompleted) {
        completer.completeError(TimeoutException('WebSocket connect timed out', budget));
      }
    });
    WebSocket.connect(wsUri.toString(), headers: headers, customClient: _client).then(
      (ws) {
        timer.cancel();
        if (timedOut || _closed) {
          unawaited(ws.close().catchError((_) {}));
          return;
        }
        if (!completer.isCompleted) completer.complete(ws);
      },
      onError: (Object err, StackTrace st) {
        timer.cancel();
        if (!completer.isCompleted) completer.completeError(err, st);
      },
    );
    return completer.future;
  }

  /// Probe stock DSH's public unauthenticated SSE endpoint (`GET /plugins/events`)
  /// to reliably detect a genuine DSH server and read its exact `release.version`
  /// even BEFORE authentication (returns `null` if not DSH or unreachable).
  Future<String?> probeDshSseVersion({Duration timeout = const Duration(seconds: 4)}) async {
    if (_closed || endpoint.isUnixSocket) return null;
    HttpClientRequest? req;
    final deadline = DateTime.now().add(timeout);
    Duration rem() {
      final d = deadline.difference(DateTime.now());
      return d > const Duration(milliseconds: 200) ? d : const Duration(milliseconds: 200);
    }
    try {
      final uri = endpoint.resolveHttpUri('/plugins/events');
      req = await _openUrlWithTimeout('GET', uri, rem());
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      final res = await _closeRequestWithTimeout(req, rem());
      if (res.statusCode >= 300 && res.statusCode < 400) {
        unawaited(_drainResponseWithTimeout(res, const Duration(milliseconds: 500)).catchError((_) {}));
        return null;
      }
      if (res.statusCode != 200) {
        unawaited(_drainResponseWithTimeout(res, const Duration(milliseconds: 500)).catchError((_) {}));
        return null;
      }
      final ct = (res.headers.contentType?.mimeType ?? '').toLowerCase();
      if (!ct.contains('event-stream')) {
        unawaited(_drainResponseWithTimeout(res, const Duration(milliseconds: 500)).catchError((_) {}));
        return null;
      }
      final completer = Completer<String?>();
      final buf = StringBuffer();
      late StreamSubscription<String> sub;
      final timer = Timer(rem(), () {
        if (!completer.isCompleted) completer.complete('dsh');
        unawaited(sub.cancel().catchError((_) {}));
      });
      sub = res.transform(const Utf8Decoder(allowMalformed: true)).listen(
        (chunkText) {
          buf.write(chunkText);
          final text = buf.toString();
          final version = _extractDshVersionFromSse(text);
          if (version != null) {
            if (!completer.isCompleted) completer.complete(version);
            timer.cancel();
            unawaited(sub.cancel().catchError((_) {}));
          } else if (text.length > 131072 || (text.contains('data:') && text.contains('\n\n'))) {
            if (!completer.isCompleted) completer.complete('dsh');
            timer.cancel();
            unawaited(sub.cancel().catchError((_) {}));
          }
        },
        onError: (_) {
          timer.cancel();
          if (!completer.isCompleted) completer.complete(null);
        },
        onDone: () {
          timer.cancel();
          if (!completer.isCompleted) {
            completer.complete(_extractDshVersionFromSse(buf.toString()) ?? 'dsh');
          }
        },
        cancelOnError: true,
      );
      return await completer.future;
    } catch (_) {
      try {
        req?.abort();
      } catch (_) {}
      return null;
    }
  }

  static final RegExp _sseReleaseVerRe = RegExp(
    r'"release"\s*:\s*\{[^{}]*"version"\s*:\s*"([^"]+)"',
  );

  static String? _extractDshVersionFromSse(String text) {
    final fastMatch = _sseReleaseVerRe.firstMatch(text);
    if (fastMatch != null) {
      final v = fastMatch.group(1)?.trim();
      if (v != null && v.isNotEmpty) return v;
    }
    for (final line in text.split('\n')) {
      final trimmed = line.trim();
      if (!trimmed.startsWith('data:')) continue;
      final payload = trimmed.substring(5).trim();
      if (payload.isEmpty) continue;
      try {
        final decoded = jsonDecode(payload);
        if (decoded is Map) {
          final graph = decoded['graph'];
          if (graph is Map) {
            final rel = graph['release'];
            if (rel is Map && rel['version'] is String && (rel['version'] as String).isNotEmpty) {
              return rel['version'] as String;
            }
          }
          if (decoded['type'] == 'graph') return 'dsh';
        }
      } catch (_) {}
    }
    return null;
  }

  static List<Cookie> _safeCookies(HttpClientResponse res) {
    try {
      return res.cookies;
    } catch (_) {
      return const <Cookie>[];
    }
  }

  bool _captureCookies(List<Cookie> parsedCookies, List<String>? rawSetCookie) {
    var addedLiveCookie = false;
    final pairs = <String, String>{};
    if (_cookieHeader != null && _cookieHeader!.isNotEmpty) {
      for (final part in _cookieHeader!.split(';')) {
        final idx = part.indexOf('=');
        if (idx > 0) {
          pairs[part.substring(0, idx).trim()] = part.substring(idx + 1).trim();
        }
      }
    }
    final handledNames = <String>{};
    final nowUtc = DateTime.now().toUtc();
    for (final c in parsedCookies) {
      handledNames.add(c.name);
      final isExpiredByDate = c.expires != null && !c.expires!.toUtc().isAfter(nowUtc);
      if ((c.maxAge != null && c.maxAge! <= 0) || isExpiredByDate || c.value.isEmpty) {
        pairs.remove(c.name);
      } else {
        pairs[c.name] = c.value;
        addedLiveCookie = true;
      }
    }
    if (rawSetCookie != null) {
      for (final raw in rawSetCookie) {
        final parts = raw.split(';');
        final first = parts.first;
        final idx = first.indexOf('=');
        if (idx <= 0) continue;
        final name = first.substring(0, idx).trim();
        if (handledNames.contains(name)) continue;
        final value = first.substring(idx + 1).trim();
        var expired = value.isEmpty;
        if (!expired) {
          for (final attr in parts.skip(1)) {
            final eq = attr.indexOf('=');
            if (eq <= 0) continue;
            final k = attr.substring(0, eq).trim().toLowerCase();
            final v = attr.substring(eq + 1).trim();
            if (k == 'max-age') {
              final secs = int.tryParse(v);
              if (secs != null && secs <= 0) {
                expired = true;
                break;
              }
            } else if (k == 'expires') {
              try {
                final dt = HttpDate.parse(v).toUtc();
                if (!dt.isAfter(nowUtc)) {
                  expired = true;
                  break;
                }
              } catch (_) {}
            }
          }
        }
        if (expired) {
          pairs.remove(name);
        } else {
          pairs[name] = value;
          addedLiveCookie = true;
        }
      }
    }
    final next = pairs.isEmpty
        ? null
        : pairs.entries.map((e) => '${e.key}=${e.value}').join('; ');
    if (next != _cookieHeader) {
      _cookieHeader = next;
      _onCookieUpdated?.call(next ?? '');
    }
    return addedLiveCookie;
  }

  int _computeReloadWaitMs(int reloadRetryAttempt, String? retryAfter) {
    final delaysMs = endpoint.isUnixSocket
        ? const <int>[100, 220, 420, 750, 1200]
        : const <int>[220, 450, 800, 1300];
    final base = delaysMs[reloadRetryAttempt.clamp(0, delaysMs.length - 1)];
    final retryAfterSec = int.tryParse(retryAfter ?? '');
    // Keep progressive backoff on UDS so `Retry-After: 1` doesn't defeat fast initial retries,
    // and add +/- 20% jitter to avoid thundering-herd retries across concurrent requests.
    final raw = (retryAfterSec != null && retryAfterSec > 0 && !endpoint.isUnixSocket)
        ? math.max(base, (retryAfterSec * 1000).clamp(200, 1500))
        : base;
    final jitter = 0.8 + GbridgeStreamClient._jitterRng.nextDouble() * 0.4;
    return (raw * jitter).round().clamp(80, 2000);
  }

  static const GbridgeException _requestCancelledError = GbridgeException(
    status: 0,
    code: 'gbridge/cancelled',
    message: 'request cancelled',
  );

  Future<T> _raceWithCancel<T>(
    Future<T> op,
    Future<void>? cancelSignal, {
    bool Function()? isCancelled,
    void Function()? onCancel,
  }) {
    if (cancelSignal == null) return op;
    if (isCancelled?.call() == true) {
      op.ignore();
      return Future<T>.error(_requestCancelledError);
    }
    final completer = Completer<T>();
    op.then(
      (value) {
        if (!completer.isCompleted) completer.complete(value);
      },
      onError: (Object err, StackTrace st) {
        if (!completer.isCompleted) completer.completeError(err, st);
      },
    );
    cancelSignal.then(
      (_) {
        onCancel?.call();
        if (!completer.isCompleted) completer.completeError(_requestCancelledError);
      },
      onError: (_) {
        onCancel?.call();
        if (!completer.isCompleted) completer.completeError(_requestCancelledError);
      },
    );
    return completer.future;
  }

  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
  }) =>
      requestJsonCancellable(
        method,
        path,
        query: query,
        body: body,
        retryAuth: retryAuth,
        reloadRetryAttempt: reloadRetryAttempt,
      );

  /// Sends an HTTP JSON request with optional [cancelSignal] that immediately aborts
  /// the in-flight [HttpClientRequest] and throws `gbridge/cancelled`.
  Future<Map<String, dynamic>> requestJsonCancellable(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
    Future<void>? cancelSignal,
  }) async {
    final usedCookie = _cookieHeader;
    final res = await _send(
      method,
      path,
      query: query,
      jsonBody: body,
      maxBytes: defaultMaxJsonBytes,
      cancelSignal: cancelSignal,
    );
    final maxReloadAttempts = endpoint.isUnixSocket ? 5 : 4;
    if (_shouldRetry503(res, method) && reloadRetryAttempt < maxReloadAttempts) {
      // Absorb transient post-boot Cordis profile hot-reloads (`503 gbridge/reloading`)
      // without failing initial model/session/workspace hydration!
      await _raceWithCancel(
        Future<void>.delayed(Duration(milliseconds: _computeReloadWaitMs(reloadRetryAttempt, res.retryAfter))),
        cancelSignal,
      );
      if (_closed) {
        throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
      }
      return requestJsonCancellable(
        method,
        path,
        query: query,
        body: body,
        retryAuth: retryAuth,
        reloadRetryAttempt: reloadRetryAttempt + 1,
        cancelSignal: cancelSignal,
      );
    }
    if (res.statusCode == 401 && retryAuth && !endpoint.isUnixSocket && (endpoint.token?.isNotEmpty ?? false)) {
      if (_cookieHeader != null && _cookieHeader != usedCookie) {
        if (_closed) {
          throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
        }
        return requestJsonCancellable(
          method,
          path,
          query: query,
          body: body,
          retryAuth: false,
          reloadRetryAttempt: reloadRetryAttempt,
          cancelSignal: cancelSignal,
        );
      }
      // Do NOT wipe `_cookieHeader` before `exchangeAuthToken()` so reverse-proxy / SSO cookies
      // (Cloudflare Access, Authelia, etc.) stay attached to the token-exchange request!
      final exchanged = await _raceWithCancel(exchangeAuthToken(), cancelSignal);
      if (_closed) {
        throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
      }
      if (exchanged) {
        return requestJsonCancellable(
          method,
          path,
          query: query,
          body: body,
          retryAuth: false,
          reloadRetryAttempt: reloadRetryAttempt,
          cancelSignal: cancelSignal,
        );
      }
      if (_lastAuthExchangeRejected && _cookieHeader == usedCookie && _cookieHeader != null) {
        evictDshAuthCookies();
      }
    }
    return _decodeJsonResponse(res);
  }

  Future<Uint8List> requestBytes(
    String method,
    String path, {
    Map<String, String>? query,
    Uint8List? bodyBytes,
    String? contentType,
    int maxBytes = defaultMaxBytes,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
  }) async {
    final usedCookie = _cookieHeader;
    final res = await _send(
      method,
      path,
      query: query,
      rawBody: bodyBytes,
      contentType: contentType,
      maxBytes: maxBytes,
    );
    final maxReloadAttempts = endpoint.isUnixSocket ? 5 : 4;
    if (_shouldRetry503(res, method) && reloadRetryAttempt < maxReloadAttempts) {
      await Future<void>.delayed(Duration(milliseconds: _computeReloadWaitMs(reloadRetryAttempt, res.retryAfter)));
      if (_closed) {
        throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
      }
      return requestBytes(
        method,
        path,
        query: query,
        bodyBytes: bodyBytes,
        contentType: contentType,
        maxBytes: maxBytes,
        retryAuth: retryAuth,
        reloadRetryAttempt: reloadRetryAttempt + 1,
      );
    }
    if ((res.statusCode == 401 || (res.statusCode >= 300 && res.statusCode < 400)) &&
        retryAuth &&
        !endpoint.isUnixSocket &&
        (endpoint.token?.isNotEmpty ?? false)) {
      if (_cookieHeader != null && _cookieHeader != usedCookie) {
        if (_closed) {
          throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
        }
        return requestBytes(
          method,
          path,
          query: query,
          bodyBytes: bodyBytes,
          contentType: contentType,
          maxBytes: maxBytes,
          retryAuth: false,
          reloadRetryAttempt: reloadRetryAttempt,
        );
      }
      final exchanged = await exchangeAuthToken();
      if (_closed) {
        throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
      }
      if (exchanged) {
        return requestBytes(
          method,
          path,
          query: query,
          bodyBytes: bodyBytes,
          contentType: contentType,
          maxBytes: maxBytes,
          retryAuth: false,
          reloadRetryAttempt: reloadRetryAttempt,
        );
      }
      if (_lastAuthExchangeRejected && _cookieHeader == usedCookie && _cookieHeader != null) {
        evictDshAuthCookies();
      }
    }
    if (res.statusCode >= 300 && res.statusCode < 400) {
      throw GbridgeException(
        status: res.statusCode,
        code: 'gbridge/html_response',
        message: '目标重定向至登录认证页 (HTTP ${res.statusCode})',
      );
    }
    if (res.statusCode >= 400) {
      _throwResponseError(res);
    }
    return res.bytes;
  }

  /// Streams a potentially large binary response directly into [sink] chunk-by-chunk
  /// without buffering the entire payload in memory, supporting progress reporting and cancellation.
  Future<int> downloadToSink(
    String method,
    String path,
    Sink<List<int>> sink, {
    Map<String, String>? query,
    Uint8List? bodyBytes,
    String? contentType,
    int? maxBytes,
    Future<void>? cancelSignal,
    void Function(int received, int? total)? onProgress,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
    bool closeSink = false,
  }) async {
    if (_closed) {
      throw const GbridgeException(
        status: 0,
        code: 'gbridge/client_closed',
        message: 'transport is closed',
      );
    }
    final usedCookie = _cookieHeader;
    final uri = endpoint.resolveHttpUri(path, query);
    var cancelled = false;
    var finished = false;
    HttpClientRequest? activeReq;
    StreamSubscription<List<int>>? activeSub;
    Completer<int>? streamCompleter;
    Timer? idleTimer;
    void Function()? cancelActiveRead;

    void cancelIdleTimer() {
      idleTimer?.cancel();
      idleTimer = null;
    }

    void triggerCancel() {
      if (finished || cancelled) return;
      cancelled = true;
      cancelIdleTimer();
      try {
        activeReq?.abort();
      } catch (_) {}
      final cancelRead = cancelActiveRead;
      cancelActiveRead = null;
      cancelRead?.call();
      final sub = activeSub;
      activeSub = null;
      if (sub != null) {
        unawaited(sub.cancel().catchError((_) {}));
      }
      final comp = streamCompleter;
      if (comp != null && !comp.isCompleted) {
        comp.completeError(const GbridgeException(
          status: 0,
          code: 'gbridge/cancelled',
          message: 'download cancelled',
        ));
      }
    }

    Future<T> raceCancel<T>(Future<T> op) {
      if (cancelSignal == null) return op;
      if (cancelled) {
        op.ignore();
        return Future<T>.error(const GbridgeException(
          status: 0,
          code: 'gbridge/cancelled',
          message: 'download cancelled',
        ));
      }
      final comp = Completer<T>();
      op.then(
        (v) {
          if (!comp.isCompleted) comp.complete(v);
        },
        onError: (Object err, StackTrace st) {
          if (!comp.isCompleted) comp.completeError(err, st);
        },
      );
      cancelSignal.then(
        (_) {
          triggerCancel();
          if (!comp.isCompleted) {
            comp.completeError(const GbridgeException(
              status: 0,
              code: 'gbridge/cancelled',
              message: 'download cancelled',
            ));
          }
        },
        onError: (_) {
          triggerCancel();
          if (!comp.isCompleted) {
            comp.completeError(const GbridgeException(
              status: 0,
              code: 'gbridge/cancelled',
              message: 'download cancelled',
            ));
          }
        },
      );
      return comp.future;
    }

    Future<Uint8List> readErrorBytes(HttpClientResponse res) {
      if (cancelled) {
        unawaited(res.listen((_) {}).cancel().catchError((_) {}));
        return Future<Uint8List>.error(const GbridgeException(
          status: 0,
          code: 'gbridge/cancelled',
          message: 'download cancelled',
        ));
      }
      return raceCancel(
        _readResponseBytes(
          res,
          const Duration(seconds: 3),
          maxBytes: 64 * 1024,
          registerCancel: (cb) {
            cancelActiveRead = cb;
            if (cancelled) cb();
          },
        ),
      ).whenComplete(() {
        cancelActiveRead = null;
      });
    }

    if (cancelSignal != null) {
      unawaited(cancelSignal.then((_) => triggerCancel(), onError: (_) => triggerCancel()));
    }

    final deadline = DateTime.now().add(timeout);
    try {
      final openBudget = deadline.difference(DateTime.now());
      if (openBudget <= Duration.zero) {
        throw TimeoutException('HTTP openUrl timed out', timeout);
      }
      final req = await raceCancel(_openUrlWithTimeout(method, uri, openBudget));
      activeReq = req;
      if (cancelled) {
        try {
          req.abort();
        } catch (_) {}
        throw const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled');
      }
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader, 'application/octet-stream, application/json');
      for (final entry in buildAuthHeaders().entries) {
        req.headers.set(entry.key, entry.value);
      }
      if (bodyBytes != null) {
        req.headers.set(
          HttpHeaders.contentTypeHeader,
          contentType ?? 'application/octet-stream',
        );
        req.contentLength = bodyBytes.length;
        req.add(bodyBytes);
      }

      final closeBudget = deadline.difference(DateTime.now());
      if (closeBudget <= Duration.zero) {
        throw TimeoutException('HTTP response headers timed out', timeout);
      }
      final res = await raceCancel(_closeRequestWithTimeout(req, closeBudget));
      if (cancelled) {
        unawaited(res.listen((_) {}).cancel().catchError((_) {}));
        throw const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled');
      }
      _captureCookies(_safeCookies(res), res.headers[HttpHeaders.setCookieHeader]);

      if (res.statusCode == 503) {
        final errBytes = await readErrorBytes(res);
        final rawErr = _RawHttpResponse(
          statusCode: res.statusCode,
          contentType: res.headers.contentType?.mimeType ?? '',
          bytes: errBytes,
          retryAfter: res.headers.value(HttpHeaders.retryAfterHeader),
        );
        final maxReloadAttempts = endpoint.isUnixSocket ? 5 : 4;
        if (_shouldRetry503(rawErr, method) && reloadRetryAttempt < maxReloadAttempts) {
          finished = true;
          await raceCancel(
            Future<void>.delayed(Duration(milliseconds: _computeReloadWaitMs(reloadRetryAttempt, rawErr.retryAfter))),
          );
          if (_closed) {
            throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
          }
          if (cancelled) {
            throw const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled');
          }
          return downloadToSink(
            method,
            path,
            sink,
            query: query,
            bodyBytes: bodyBytes,
            contentType: contentType,
            maxBytes: maxBytes,
            cancelSignal: cancelSignal,
            onProgress: onProgress,
            retryAuth: retryAuth,
            reloadRetryAttempt: reloadRetryAttempt + 1,
            closeSink: closeSink,
          );
        }
        _throwResponseError(rawErr);
      }

      if ((res.statusCode == 401 || (res.statusCode >= 300 && res.statusCode < 400)) &&
          retryAuth &&
          !endpoint.isUnixSocket &&
          (endpoint.token?.isNotEmpty ?? false)) {
        final errBytes = await readErrorBytes(res);
        finished = true;
        if (_cookieHeader != null && _cookieHeader != usedCookie) {
          if (_closed) {
            throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
          }
          return downloadToSink(
            method,
            path,
            sink,
            query: query,
            bodyBytes: bodyBytes,
            contentType: contentType,
            maxBytes: maxBytes,
            cancelSignal: cancelSignal,
            onProgress: onProgress,
            retryAuth: false,
            reloadRetryAttempt: reloadRetryAttempt,
            closeSink: closeSink,
          );
        }
        final exchanged = await raceCancel(exchangeAuthToken());
        if (_closed) {
          throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
        }
        if (cancelled) {
          throw const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled');
        }
        if (exchanged) {
          return downloadToSink(
            method,
            path,
            sink,
            query: query,
            bodyBytes: bodyBytes,
            contentType: contentType,
            maxBytes: maxBytes,
            cancelSignal: cancelSignal,
            onProgress: onProgress,
            retryAuth: false,
            reloadRetryAttempt: reloadRetryAttempt,
            closeSink: closeSink,
          );
        }
        if (_lastAuthExchangeRejected && _cookieHeader == usedCookie && _cookieHeader != null) {
          evictDshAuthCookies();
        }
        if (res.statusCode >= 300 && res.statusCode < 400) {
          throw GbridgeException(
            status: res.statusCode,
            code: 'gbridge/html_response',
            message: '目标重定向至登录认证页 (HTTP ${res.statusCode})',
          );
        }
        _throwResponseError(_RawHttpResponse(
          statusCode: res.statusCode,
          contentType: res.headers.contentType?.mimeType ?? '',
          bytes: errBytes,
        ));
      }

      if (res.statusCode >= 300 && res.statusCode < 400) {
        unawaited(_drainResponseWithTimeout(res, const Duration(seconds: 2)).catchError((_) {}));
        throw GbridgeException(
          status: res.statusCode,
          code: 'gbridge/html_response',
          message: '目标重定向至登录认证页 (HTTP ${res.statusCode})',
        );
      }
      if (res.statusCode >= 400) {
        final errBytes = await readErrorBytes(res);
        _throwResponseError(_RawHttpResponse(
          statusCode: res.statusCode,
          contentType: res.headers.contentType?.mimeType ?? '',
          bytes: errBytes,
        ));
      }

      final totalHeader = res.contentLength >= 0 ? res.contentLength : null;
      if (maxBytes != null && totalHeader != null && totalHeader > maxBytes) {
        unawaited(res.listen((_) {}).cancel().catchError((_) {}));
        throw GbridgeException(
          status: 413,
          code: 'gbridge/response_too_large',
          message: 'HTTP response exceeds $maxBytes bytes safety limit',
        );
      }

      if (cancelled) {
        unawaited(res.listen((_) {}).cancel().catchError((_) {}));
        throw const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled');
      }

      final comp = Completer<int>();
      streamCompleter = comp;
      var received = 0;

      void resetIdleTimer() {
        cancelIdleTimer();
        idleTimer = Timer(timeout, () {
          idleTimer = null;
          final sub = activeSub;
          activeSub = null;
          if (sub != null) unawaited(sub.cancel().catchError((_) {}));
          if (!comp.isCompleted) {
            comp.completeError(TimeoutException('HTTP download stream timed out', timeout));
          }
        });
      }

      resetIdleTimer();
      activeSub = res.listen(
        (chunk) {
          if (cancelled || _closed) {
            cancelIdleTimer();
            final sub = activeSub;
            activeSub = null;
            if (sub != null) unawaited(sub.cancel().catchError((_) {}));
            if (!comp.isCompleted) {
              comp.completeError(_closed
                  ? const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed')
                  : const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled'));
            }
            return;
          }
          resetIdleTimer();
          received += chunk.length;
          if (maxBytes != null && received > maxBytes) {
            cancelIdleTimer();
            final sub = activeSub;
            activeSub = null;
            if (sub != null) unawaited(sub.cancel().catchError((_) {}));
            if (!comp.isCompleted) {
              comp.completeError(GbridgeException(
                status: 413,
                code: 'gbridge/response_too_large',
                message: 'HTTP response exceeds $maxBytes bytes safety limit',
              ));
            }
            return;
          }
          try {
            sink.add(chunk);
            onProgress?.call(received, totalHeader);
          } catch (err, st) {
            cancelIdleTimer();
            final sub = activeSub;
            activeSub = null;
            if (sub != null) unawaited(sub.cancel().catchError((_) {}));
            if (!comp.isCompleted) {
              comp.completeError(err, st);
            }
          }
        },
        onError: (Object err, StackTrace st) {
          cancelIdleTimer();
          if (!comp.isCompleted) comp.completeError(err, st);
        },
        onDone: () {
          cancelIdleTimer();
          if (closeSink) {
            try {
              sink.close();
            } catch (_) {}
          }
          if (!comp.isCompleted) comp.complete(received);
        },
        cancelOnError: true,
      );
      if (cancelled) {
        triggerCancel();
      }
      return await comp.future;
    } catch (_) {
      try {
        activeReq?.abort();
      } catch (_) {}
      rethrow;
    } finally {
      finished = true;
      cancelActiveRead = null;
      cancelIdleTimer();
    }
  }

  /// Proxies an HTTP request to `/gbridge/v1/preview/:port/...` preserving upstream dev-server
  /// HTTP status codes (e.g. 200, 304, 404) and `Content-Type` header for local WebView rendering.
  Future<PreviewHttpResult> requestPreview(
    String method,
    String path, {
    Map<String, String>? query,
    String? rawQuery,
    Uint8List? bodyBytes,
    String? contentType,
    int maxBytes = defaultMaxBytes,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
  }) async {
    final usedCookie = _cookieHeader;
    final res = await _send(
      method,
      path,
      query: query,
      rawQuery: rawQuery,
      rawBody: bodyBytes,
      contentType: contentType,
      maxBytes: maxBytes,
    );
    final maxReloadAttempts = endpoint.isUnixSocket ? 5 : 4;
    if (_shouldRetry503(res, method) && reloadRetryAttempt < maxReloadAttempts) {
      await Future<void>.delayed(Duration(milliseconds: _computeReloadWaitMs(reloadRetryAttempt, res.retryAfter)));
      if (_closed) {
        throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
      }
      return requestPreview(
        method,
        path,
        query: query,
        rawQuery: rawQuery,
        bodyBytes: bodyBytes,
        contentType: contentType,
        maxBytes: maxBytes,
        retryAuth: retryAuth,
        reloadRetryAttempt: reloadRetryAttempt + 1,
      );
    }
    if (res.statusCode == 401 &&
        retryAuth &&
        !endpoint.isUnixSocket &&
        (endpoint.token?.isNotEmpty ?? false)) {
      if (_cookieHeader != null && _cookieHeader != usedCookie) {
        if (_closed) {
          throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
        }
        return requestPreview(
          method,
          path,
          query: query,
          rawQuery: rawQuery,
          bodyBytes: bodyBytes,
          contentType: contentType,
          maxBytes: maxBytes,
          retryAuth: false,
          reloadRetryAttempt: reloadRetryAttempt,
        );
      }
      final exchanged = await exchangeAuthToken();
      if (_closed) {
        throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
      }
      if (exchanged) {
        return requestPreview(
          method,
          path,
          query: query,
          rawQuery: rawQuery,
          bodyBytes: bodyBytes,
          contentType: contentType,
          maxBytes: maxBytes,
          retryAuth: false,
          reloadRetryAttempt: reloadRetryAttempt,
        );
      }
    }
    return PreviewHttpResult(
      statusCode: res.statusCode,
      contentType: res.fullContentType.isNotEmpty
          ? res.fullContentType
          : (res.contentType.isNotEmpty ? res.contentType : 'application/octet-stream'),
      bytes: res.bytes,
      upstreamLocation: res.upstreamLocation,
    );
  }

  /// Lightweight probe run only after a WebSocket upgrade fails with 302/redirect or
  /// an unknown non-101 status, distinguishing reverse-proxy SSO login walls
  /// (Cloudflare Access / Authelia / 401 / 403) from transient 502/503/504 restarts.
  Future<bool> _probeWsUpgradeAuthRedirect(String wsPath) async {
    if (_closed || endpoint.isUnixSocket) return false;
    HttpClientRequest? req;
    final deadline = DateTime.now().add(const Duration(seconds: 4));
    Duration rem() {
      final d = deadline.difference(DateTime.now());
      return d > const Duration(milliseconds: 200) ? d : const Duration(milliseconds: 200);
    }
    try {
      final probeUri = endpoint.resolveHttpUri(wsPath);
      req = await _openUrlWithTimeout('GET', probeUri, rem());
      req.followRedirects = false;
      buildAuthHeaders().forEach(req.headers.set);
      final res = await _closeRequestWithTimeout(req, rem());
      final status = res.statusCode;
      final location = (res.headers.value(HttpHeaders.locationHeader) ?? '').toLowerCase();
      final ct = (res.headers.contentType?.mimeType ?? '').toLowerCase();
      unawaited(_drainResponseWithTimeout(res, const Duration(milliseconds: 500)).catchError((_) {}));
      if (status == 401 || status == 403) return true;
      if (status == 302 || status == 303 || status == 307 || status == 308) {
        return location.isNotEmpty;
      }
      if (status == 200 && ct.contains('text/html')) {
        return true;
      }
      return false;
    } catch (_) {
      try {
        req?.abort();
      } catch (_) {}
      return false;
    }
  }

  static bool _isTransientWsHttpStatus(int? status) =>
      status == 408 ||
      status == 429 ||
      status == 500 ||
      status == 502 ||
      status == 503 ||
      status == 504 ||
      status == 404 ||
      status == 426;

  Future<WebSocket> openWebSocket(String path) async {
    // `/gbridge/v1/stream` accepts `Authorization: Bearer` directly on WS upgrade, avoiding a
    // blocking cookie-exchange round-trip! For stock DSH `/api/remote.mux`, exchange at most once
    // upfront when no cookie is cached yet (401/302 fallback still retries below if needed).
    final isGbridgeWs = path.startsWith('/gbridge/');
    if (!endpoint.isUnixSocket &&
        !isGbridgeWs &&
        !_authExchangeAttempted &&
        (_cookieHeader == null || _cookieHeader!.isEmpty) &&
        (endpoint.token?.isNotEmpty ?? false)) {
      await exchangeAuthToken();
    }
    final wsUri = endpoint.resolveWsUri(path);
    final usedCookie = _cookieHeader;
    try {
      return await _connectWsWithTimeout(wsUri, buildAuthHeaders(), timeout);
    } on WebSocketException catch (e) {
      WebSocketException lastWsErr = e;
      // Dart's `WebSocketException.httpStatusCode` carries the exact HTTP status (NEVER inside `e.message`!).
      final initialStatus = e.httpStatusCode;
      final isTransientInitial = _isTransientWsHttpStatus(initialStatus);
      final isLikelyWsAuthFailure = !isTransientInitial &&
          (initialStatus == 401 ||
              initialStatus == 403 ||
              initialStatus == 302 ||
              initialStatus == 303 ||
              initialStatus == 307 ||
              initialStatus == 308 ||
              (initialStatus == null && (usedCookie == null || usedCookie.isEmpty)));
      if (!endpoint.isUnixSocket &&
          isLikelyWsAuthFailure &&
          (endpoint.token?.isNotEmpty ?? false)) {
        if ((initialStatus == 401 || initialStatus == 403) &&
            usedCookie != null &&
            usedCookie.isNotEmpty) {
          // Evict stale DSH/gbridge session cookies (preserving reverse-proxy SSO cookies)
          // before re-running token exchange so stale auth cookies don't block or mask renewal!
          evictDshAuthCookies();
        }
        final exchanged = await exchangeAuthToken();
        if (exchanged) {
          try {
            return await _connectWsWithTimeout(wsUri, buildAuthHeaders(), timeout);
          } on WebSocketException catch (retryErr) {
            lastWsErr = retryErr;
          }
        } else if (_lastAuthExchangeRejected && _cookieHeader != null) {
          evictDshAuthCookies();
        }
      }
      final lastStatus = lastWsErr.httpStatusCode;
      // NEVER probe redirect/HTML auth walls on transient 502/503/504/500/429 server restarts!
      if (!endpoint.isUnixSocket &&
          !_isTransientWsHttpStatus(lastStatus) &&
          (lastStatus == 301 ||
              lastStatus == 302 ||
              lastStatus == 303 ||
              lastStatus == 307 ||
              lastStatus == 308 ||
              lastStatus == 200 ||
              lastStatus == null)) {
        final authRequired = await _probeWsUpgradeAuthRedirect(path);
        if (authRequired) {
          throw const GbridgeException(
            status: 401,
            code: 'gbridge/ws_auth_redirect',
            message: 'WebSocket upgrade requires authentication (HTTP redirect or login gate)',
          );
        }
      }
      if (lastStatus == 401 || lastStatus == 403) {
        throw GbridgeException(
          status: lastStatus!,
          code: 'gbridge/unauthorized',
          message: lastWsErr.message.isNotEmpty
              ? lastWsErr.message
              : 'WebSocket upgrade rejected (HTTP $lastStatus)',
        );
      }
      throw lastWsErr;
    }
  }

  Future<GbridgeRawWebSocket> openRawWebSocket(String path) async {
    final ws = await openWebSocket(path);
    ws.pingInterval = const Duration(seconds: 15);
    return _IoRawWebSocket(ws);
  }

  /// Default safety cap for JSON API responses (16 MiB) to prevent cross-isolate decode OOM.
  static const int defaultMaxJsonBytes = 16 * 1024 * 1024;

  /// Default safety cap for binary responses (64 MiB); callers may override via `maxBytes`.
  static const int defaultMaxBytes = 64 * 1024 * 1024;

  Future<Uint8List> _readResponseBytes(
    HttpClientResponse res,
    Duration budget, {
    int maxBytes = defaultMaxBytes,
    void Function(void Function())? registerCancel,
  }) {
    if (res.contentLength > maxBytes) {
      unawaited(res.listen((_) {}).cancel().catchError((_) {}));
      return Future<Uint8List>.error(GbridgeException(
        status: 413,
        code: 'gbridge/response_too_large',
        message: 'HTTP response exceeds $maxBytes bytes safety limit',
      ));
    }
    final completer = Completer<Uint8List>();
    final builder = BytesBuilder(copy: false);
    var total = 0;
    late StreamSubscription<List<int>> sub;
    final timer = Timer(budget, () {
      if (!completer.isCompleted) {
        completer.completeError(TimeoutException('HTTP response read timed out', budget));
      }
      unawaited(sub.cancel().catchError((_) {}));
    });
    sub = res.listen(
      (chunk) {
        total += chunk.length;
        if (total > maxBytes) {
          timer.cancel();
          unawaited(sub.cancel().catchError((_) {}));
          if (!completer.isCompleted) {
            completer.completeError(GbridgeException(
              status: 413,
              code: 'gbridge/response_too_large',
              message: 'HTTP response exceeds $maxBytes bytes safety limit',
            ));
          }
          return;
        }
        builder.add(chunk);
      },
      onError: (Object err, StackTrace st) {
        timer.cancel();
        if (!completer.isCompleted) completer.completeError(err, st);
      },
      onDone: () {
        timer.cancel();
        if (!completer.isCompleted) completer.complete(builder.takeBytes());
      },
      cancelOnError: true,
    );
    registerCancel?.call(() {
      timer.cancel();
      unawaited(sub.cancel().catchError((_) {}));
      if (!completer.isCompleted) {
        completer.completeError(_requestCancelledError);
      }
    });
    return completer.future;
  }

  static bool _isRetryableStaleSocketError(Object err) {
    if (err is HttpException) {
      final lower = err.message.toLowerCase();
      return lower.contains('connection closed before full header') ||
          lower.contains('connection closed while receiving data') ||
          lower.contains('connection reset');
    }
    if (err is SocketException) {
      final lower = '${err.message} ${err.osError?.message ?? ''}'.toLowerCase();
      return lower.contains('broken pipe') ||
          lower.contains('connection reset') ||
          lower.contains('software caused connection abort');
    }
    return false;
  }

  Future<_RawHttpResponse> _send(
    String method,
    String path, {
    Map<String, String>? query,
    String? rawQuery,
    Object? jsonBody,
    Uint8List? rawBody,
    String? contentType,
    int maxBytes = defaultMaxBytes,
    bool forceFreshConnection = false,
    DateTime? totalDeadline,
    Future<void>? cancelSignal,
  }) async {
    if (_closed) {
      throw const GbridgeException(
        status: 0,
        code: 'gbridge/client_closed',
        message: 'transport is closed',
      );
    }
    final upperMethod = method.toUpperCase();
    final isIdempotent = upperMethod == 'GET' || upperMethod == 'HEAD' || upperMethod == 'OPTIONS';
    final uri = endpoint.resolveHttpUri(path, query, rawQuery);
    final deadline = totalDeadline ?? DateTime.now().add(timeout);
    var cancelled = false;
    var finished = false;
    HttpClientRequest? activeReq;
    void Function()? cancelActiveRead;

    void triggerCancel() {
      if (finished || cancelled) return;
      cancelled = true;
      try {
        activeReq?.abort();
      } catch (_) {}
      final cancelRead = cancelActiveRead;
      cancelActiveRead = null;
      cancelRead?.call();
    }

    if (cancelSignal != null) {
      unawaited(cancelSignal.then((_) => triggerCancel(), onError: (_) => triggerCancel()));
    }

    final openBudget = deadline.difference(DateTime.now());
    if (openBudget <= Duration.zero) {
      throw TimeoutException('HTTP request timed out', timeout);
    }
    try {
      final openFuture = _openUrlWithTimeout(method, uri, openBudget);
      if (cancelSignal != null) {
        unawaited(openFuture.then(
          (req) {
            if (cancelled || finished) {
              try {
                req.abort();
              } catch (_) {}
            }
          },
          onError: (_) {},
        ));
      }
      final req = await _raceWithCancel(
        openFuture,
        cancelSignal,
        isCancelled: () => cancelled,
        onCancel: triggerCancel,
      );
      activeReq = req;
      if (cancelled) {
        try {
          req.abort();
        } catch (_) {}
        throw _requestCancelledError;
      }
      req.followRedirects = false;
      if (forceFreshConnection) {
        req.persistentConnection = false;
        req.headers.set(HttpHeaders.connectionHeader, 'close');
      }
      req.headers.set(HttpHeaders.acceptHeader, 'application/json, application/octet-stream');
      for (final entry in buildAuthHeaders().entries) {
        req.headers.set(entry.key, entry.value);
      }

      if (jsonBody != null) {
        final encoded = utf8.encode(jsonEncode(jsonBody));
        req.headers.contentType = ContentType.json;
        req.contentLength = encoded.length;
        req.add(encoded);
      } else if (rawBody != null) {
        req.headers.set(
          HttpHeaders.contentTypeHeader,
          contentType ?? 'application/octet-stream',
        );
        req.contentLength = rawBody.length;
        req.add(rawBody);
      }

      final remClose = deadline.difference(DateTime.now());
      if (remClose <= Duration.zero) {
        throw TimeoutException('HTTP response headers timed out', timeout);
      }
      final res = await _raceWithCancel(
        _closeRequestWithTimeout(req, remClose),
        cancelSignal,
        isCancelled: () => cancelled,
        onCancel: triggerCancel,
      );
      if (cancelled) {
        unawaited(res.listen((_) {}).cancel().catchError((_) {}));
        throw _requestCancelledError;
      }
      _captureCookies(_safeCookies(res), res.headers[HttpHeaders.setCookieHeader]);
      final remRead = deadline.difference(DateTime.now());
      if (remRead <= Duration.zero) {
        unawaited(res.listen((_) {}).cancel().catchError((_) {}));
        throw TimeoutException('HTTP response read timed out', timeout);
      }
      final bytes = await _raceWithCancel(
        _readResponseBytes(
          res,
          remRead,
          maxBytes: maxBytes,
          registerCancel: (cb) {
            cancelActiveRead = cb;
            if (cancelled) cb();
          },
        ),
        cancelSignal,
        isCancelled: () => cancelled,
        onCancel: triggerCancel,
      );
      return _RawHttpResponse(
        statusCode: res.statusCode,
        contentType: res.headers.contentType?.mimeType ?? '',
        fullContentType: res.headers.value(HttpHeaders.contentTypeHeader) ?? '',
        upstreamLocation: res.headers.value('x-gbridge-upstream-location'),
        bytes: bytes,
        retryAfter: res.headers.value(HttpHeaders.retryAfterHeader),
      );
    } catch (err) {
      try {
        activeReq?.abort();
      } catch (_) {}
      if (cancelled || (err is GbridgeException && err.isCancelled)) {
        throw _requestCancelledError;
      }
      // Transparently retry ONCE on a fresh non-pooled socket when an idempotent read hits a
      // closing server keep-alive socket (EPIPE / ECONNRESET / Connection closed before header),
      // sharing the original total deadline so worst-case latency never doubles!
      if (isIdempotent &&
          !forceFreshConnection &&
          !_closed &&
          _isRetryableStaleSocketError(err) &&
          DateTime.now().isBefore(deadline)) {
        finished = true;
        return _send(
          method,
          path,
          query: query,
          rawQuery: rawQuery,
          jsonBody: jsonBody,
          rawBody: rawBody,
          contentType: contentType,
          maxBytes: maxBytes,
          forceFreshConnection: true,
          totalDeadline: deadline,
          cancelSignal: cancelSignal,
        );
      }
      rethrow;
    } finally {
      finished = true;
      cancelActiveRead = null;
    }
  }

  Future<Map<String, dynamic>> _decodeJsonResponse(_RawHttpResponse res) async {
    if (res.statusCode >= 300 && res.statusCode < 400) {
      throw GbridgeException(
        status: res.statusCode,
        code: 'gbridge/html_response',
        message: '目标重定向至登录认证页 (HTTP ${res.statusCode})',
      );
    }
    if (res.statusCode >= 400) {
      _throwResponseError(res);
    }
    if (res.bytes.isEmpty) return const <String, dynamic>{};
    // Offload large JSON payloads (> 64KB, e.g. session history / diffs / files) to a worker isolate
    // so UTF-8 decoding and JSON parsing never drop UI frames on mobile!
    if (res.bytes.length > 64 * 1024) {
      final bytes = res.bytes;
      final statusCode = res.statusCode;
      final contentType = res.contentType;
      return Isolate.run(() => _decodeJsonBytesSync(bytes, statusCode, contentType));
    }
    return _decodeJsonBytesSync(res.bytes, res.statusCode, res.contentType);
  }

  static Map<String, dynamic> _decodeJsonBytesSync(
    Uint8List bytes,
    int statusCode,
    String contentType,
  ) {
    final text = utf8.decode(bytes, allowMalformed: true);
    final trimmed = text.trimLeft();
    if (contentType.toLowerCase().contains('text/html') ||
        trimmed.startsWith('<!doctype') ||
        trimmed.startsWith('<!DOCTYPE') ||
        trimmed.startsWith('<html') ||
        trimmed.startsWith('<HTML')) {
      throw GbridgeException(
        status: statusCode,
        code: 'gbridge/html_response',
        message: '目标地址返回了 HTML 网页而非 API JSON（可能为网页登录认证页或反代拦截）',
      );
    }
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) return decoded;
      return <String, dynamic>{'data': decoded};
    } on FormatException catch (e) {
      throw GbridgeException(
        status: statusCode,
        code: 'gbridge/invalid_json',
        message: '响应体不是合法的 JSON 格式: ${e.message}',
      );
    }
  }

  Never _throwResponseError(_RawHttpResponse res) {
    String code = 'gbridge/http_${res.statusCode}';
    String message = 'HTTP ${res.statusCode}';
    Object? details;
    if (res.bytes.isNotEmpty) {
      try {
        final decoded = jsonDecode(utf8.decode(res.bytes));
        if (decoded is Map<String, dynamic>) {
          final err = decoded['error'];
          if (err is Map<String, dynamic>) {
            code = err['code']?.toString() ?? code;
            message = err['message']?.toString() ?? message;
            details = err['details'];
          } else {
            code = decoded['code']?.toString() ?? code;
            message = decoded['message']?.toString() ?? message;
          }
        }
      } catch (_) {
        message = utf8.decode(res.bytes, allowMalformed: true).trim();
        if (message.isEmpty) message = 'HTTP ${res.statusCode}';
      }
    }
    throw GbridgeException(
      status: res.statusCode,
      code: code,
      message: message,
      details: details,
    );
  }

  void close({bool force = false}) {
    if (_closed) return;
    _closed = true;
    _client.close(force: force);
  }
}

class _IoRawWebSocket implements GbridgeRawWebSocket {
  _IoRawWebSocket(this._ws) {
    _sub = _ws.listen(
      (event) {
        if (event is String && !_messages.isClosed) {
          _messages.add(event);
        }
      },
      onError: (Object e, StackTrace st) {
        if (!_messages.isClosed) _messages.addError(e, st);
        if (!_done.isCompleted) _done.complete();
      },
      onDone: () {
        if (!_messages.isClosed) unawaited(_messages.close());
        if (!_done.isCompleted) _done.complete();
      },
      cancelOnError: false,
    );
  }

  final WebSocket _ws;
  final _messages = StreamController<String>.broadcast();
  final _done = Completer<void>();
  StreamSubscription<dynamic>? _sub;

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<void> get done => _done.future;

  @override
  void sendText(String text) {
    try {
      _ws.add(text);
    } catch (_) {}
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    try {
      _ws.pingInterval = null;
    } catch (_) {}
    try {
      await _ws
          .close(code ?? WebSocketStatus.normalClosure, reason ?? 'closed')
          .timeout(const Duration(milliseconds: 300), onTimeout: () => null);
    } catch (_) {}
    try {
      await _sub?.cancel().timeout(const Duration(milliseconds: 150), onTimeout: () {});
    } catch (_) {}
    _sub = null;
    if (!_messages.isClosed) await _messages.close();
    if (!_done.isCompleted) _done.complete();
  }
}

class _RawHttpResponse {
  const _RawHttpResponse({
    required this.statusCode,
    required this.contentType,
    required this.bytes,
    this.fullContentType = '',
    this.upstreamLocation,
    this.retryAfter,
  });

  final int statusCode;
  final String contentType;
  final String fullContentType;
  final String? upstreamLocation;
  final Uint8List bytes;
  final String? retryAfter;
}

/// Resilient WebSocket stream client for `/gbridge/v1/stream`:
/// - `hello` handshake with `lastBootId` & `resumeFromSeq` replay
/// - Automatic channel re-subscription & exponential backoff reconnect
/// - Heartbeat `ping`/`pong` + `ack` watermarks + `term.input`/`term.resize`
class GbridgeStreamClient implements AgentKernelStream {
  GbridgeStreamClient(
    this._transport, {
    this.wsPath = '/gbridge/v1/stream',
    this.clientId = 'grassbag-dart',
    this.coalesceMs = 16,
    this.toolOutputCoalesceMs = 100,
    this.autoReconnect = true,
    math.Random? reconnectRandom,
  }) : _reconnectBackoff = _transport.endpoint.isUnixSocket
            ? ReconnectBackoff(
                baseDelay: const Duration(milliseconds: 150),
                maxDelay: const Duration(milliseconds: 3000),
                slowPollAfterAttempts: null,
                random: reconnectRandom,
              )
            : ReconnectBackoff(
                baseDelay: const Duration(milliseconds: 500),
                maxDelay: const Duration(seconds: 30),
                slowPollAfterAttempts: maxRemoteAutoReconnectAttempts,
                slowPollMinDelay: const Duration(seconds: 24),
                slowPollMaxDelay: const Duration(seconds: 30),
                random: reconnectRandom,
              );

  final GbridgeHttpTransport _transport;
  final String wsPath;
  final String clientId;
  final int coalesceMs;
  final int toolOutputCoalesceMs;
  final bool autoReconnect;
  final ReconnectBackoff _reconnectBackoff;

  final _framesController = StreamController<StreamFrame>.broadcast();
  final _phaseController = StreamController<ConnectionPhase>.broadcast();
  final _welcomeController = StreamController<WelcomeInfo>.broadcast();
  final Set<String> _channels = <String>{'host'};
  Set<String> _sentHelloChannels = const <String>{};

  WebSocket? _ws;
  StreamSubscription<dynamic>? _wsSub;
  Timer? _reconnectTimer;
  Timer? _heartbeatTimer;
  Timer? _pongTimeoutTimer;
  Completer<bool>? _livenessProbe;
  String? _livenessProbeId;
  bool _livenessProbeRequirePong = false;

  ConnectionPhase _phase = ConnectionPhase.disconnected;
  WelcomeInfo? _lastWelcome;
  String? _lastBootId;
  int _lastSeq = 0;
  int _lastAckedSeq = 0;
  int _pendingReplayRemaining = 0;
  int _pendingReplayTargetSeq = 0;
  int _connEpoch = 0;
  int _lastInboundAtMs = 0;
  int _missedHeartbeats = 0;
  static const int maxRemoteAutoReconnectAttempts = 10;

  bool _disposed = false;
  bool _manualDisconnect = false;
  bool _reconnectPaused = false;
  bool _pendingImmediateReconnect = false;
  Completer<WelcomeInfo>? _pendingWelcome;

  VanillaDshMuxEngine? _vanillaMux;
  StreamSubscription<StreamFrame>? _muxFramesSub;
  StreamSubscription<ConnectionPhase>? _muxPhasesSub;
  StreamSubscription<WelcomeInfo>? _muxWelcomesSub;

  /// Attach a [VanillaDshMuxEngine] so this stream client transparently drives
  /// stock DSH's `/api/remote.mux` WebSocket when connecting without `dsh-gbridge`.
  void attachVanillaMux(VanillaDshMuxEngine? engine) {
    _muxFramesSub?.cancel();
    _muxPhasesSub?.cancel();
    _muxWelcomesSub?.cancel();
    _muxFramesSub = null;
    _muxPhasesSub = null;
    _muxWelcomesSub = null;
    _vanillaMux = engine;
    if (engine != null) {
      for (final ch in _channels) {
        engine.subscribe(ch);
      }
      _muxFramesSub = engine.frames.listen((f) {
        if (f.seq != null && f.seq! > _lastSeq) _lastSeq = f.seq!;
        if (!_framesController.isClosed) _framesController.add(f);
      });
      _muxPhasesSub = engine.phases.listen(_setPhase);
      _muxWelcomesSub = engine.welcomes.listen((w) {
        _lastWelcome = w;
        _lastBootId = w.bootId;
        if (!_welcomeController.isClosed) _welcomeController.add(w);
      });
    }
  }

  Stream<StreamFrame> get frames => _framesController.stream;
  Stream<ConnectionPhase> get phases => _phaseController.stream;
  Stream<WelcomeInfo> get welcomes => _welcomeController.stream;
  ConnectionPhase get phase => _vanillaMux?.phase ?? _phase;
  WelcomeInfo? get lastWelcome => _lastWelcome;
  String? get lastBootId => _lastBootId;
  int get lastSeq => _lastSeq;
  int get reconnectAttempt => _vanillaMux?.reconnectAttempt ?? _reconnectBackoff.attempt;
  Set<String> get subscribedChannels => Set.unmodifiable(_channels);

  void _closeCurrentSocket() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _pongTimeoutTimer?.cancel();
    _pongTimeoutTimer = null;
    final probe = _livenessProbe;
    _livenessProbe = null;
    _livenessProbeId = null;
    _livenessProbeRequirePong = false;
    if (probe != null && !probe.isCompleted) probe.complete(false);
    _wsSub?.cancel();
    _wsSub = null;
    final old = _ws;
    _ws = null;
    if (old != null) {
      try {
        old.pingInterval = null;
      } catch (_) {}
      unawaited(old.close().catchError((_) {}));
    }
  }

  Future<WelcomeInfo> connect() async {
    if (_vanillaMux != null) {
      return _vanillaMux!.connect();
    }
    if (_disposed) {
      throw const GbridgeException(
        status: 0,
        code: 'gbridge/stream_disposed',
        message: 'stream client has been disposed',
      );
    }
    _manualDisconnect = false;
    _reconnectPaused = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final epoch = ++_connEpoch;
    _closeCurrentSocket();
    _setPhase(_lastBootId == null ? ConnectionPhase.connecting : ConnectionPhase.reconnecting);

    final prevPending = _pendingWelcome;
    _pendingWelcome = null;
    if (prevPending != null && !prevPending.isCompleted) {
      prevPending.completeError(const GbridgeException(
        status: 0,
        code: 'gbridge/ws_superseded',
        message: 'WebSocket connection superseded',
      ));
    }

    final welcomeCompleter = Completer<WelcomeInfo>();
    // Guard against uncaught Zone errors if disconnect()/superseded fires before awaiting `.future`.
    welcomeCompleter.future.ignore();

    _activeConnects++;
    try {
      final ws = await _transport.openWebSocket(wsPath);
      if (_disposed || _manualDisconnect || epoch != _connEpoch) {
        unawaited(ws.close().catchError((_) {}));
        throw const GbridgeException(
          status: 0,
          code: 'gbridge/ws_superseded',
          message: 'WebSocket connection superseded',
        );
      }
      _pendingWelcome = welcomeCompleter;
      // Generous RFC6455 ping interval avoids false disconnects during brief Android background CPU throttling.
      ws.pingInterval = const Duration(seconds: 30);
      _lastInboundAtMs = DateTime.now().millisecondsSinceEpoch;
      _missedHeartbeats = 0;
      _ws = ws;
      _wsSub = ws.listen(
        (raw) {
          if (epoch == _connEpoch) _onRawMessage(raw);
        },
        onError: (Object _) => _handleDisconnect(epoch, closeCode: ws.closeCode),
        onDone: () => _handleDisconnect(epoch, closeCode: ws.closeCode),
        cancelOnError: true,
      );

      _sentHelloChannels = Set<String>.of(_channels);
      final pairCode = _transport.activePairCode?.trim();
      _sendJson({
        'op': 'hello',
        'v': 1,
        'clientId': clientId,
        'coalesceMs': coalesceMs,
        'toolOutputCoalesceMs': toolOutputCoalesceMs,
        'channels': _sentHelloChannels.toList(growable: false),
        if (pairCode != null && pairCode.isNotEmpty) 'pairCode': pairCode,
        if (_lastBootId != null) 'lastBootId': _lastBootId,
        if (_lastBootId != null) 'resumeFromSeq': _lastSeq,
      });

      final info = await welcomeCompleter.future.timeout(const Duration(seconds: 12));
      if (epoch != _connEpoch) return info;
      _transport.clearPairCode();
      _reconnectBackoff.reset();
      _startHeartbeat(info.heartbeatMs);
      return info;
    } catch (err) {
      if (epoch == _connEpoch) {
        // Advance epoch BEFORE closing the socket so async ws.done / onDone callbacks
        // cannot clobber ConnectionPhase.needsAuth or ConnectionPhase.error!
        _connEpoch++;
        _pendingWelcome = null;
        _closeCurrentSocket();
        final wsStatus = err is WebSocketException ? err.httpStatusCode : null;
        final errText = err.toString().toLowerCase();
        final isAuthRejected = (err is GbridgeException &&
                (err.status == 401 || err.status == 403 || err.code == 'gbridge/unauthorized')) ||
            (wsStatus == 401 || wsStatus == 403) ||
            (wsStatus == null &&
                (RegExp(r'http status code:\s*(401|403)\b').hasMatch(errText) ||
                    errText.contains('unauthorized') ||
                    errText.contains('forbidden')));
        if (isAuthRejected) {
          _pendingImmediateReconnect = false;
          _setPhase(ConnectionPhase.needsAuth);
        } else {
          final willReconnect =
              autoReconnect && !_manualDisconnect && !_disposed && !_reconnectPaused;
          if (willReconnect) {
            if (_pendingImmediateReconnect) {
              _pendingImmediateReconnect = false;
              _reconnectBackoff.reset();
              _setPhase(ConnectionPhase.reconnecting);
              _scheduleReconnect(immediate: true);
            } else {
              _setPhase(ConnectionPhase.reconnecting);
              if (_reconnectTimer == null) {
                _scheduleReconnect();
              }
            }
          } else {
            _pendingImmediateReconnect = false;
            _setPhase(_reconnectPaused ? ConnectionPhase.disconnected : ConnectionPhase.error);
          }
        }
      }
      rethrow;
    } finally {
      _activeConnects = _activeConnects > 0 ? _activeConnects - 1 : 0;
      if (_activeConnects == 0 && _pendingImmediateReconnect) {
        _pendingImmediateReconnect = false;
        if (!_disposed &&
            !_manualDisconnect &&
            !_reconnectPaused &&
            _phase != ConnectionPhase.connected &&
            _phase != ConnectionPhase.needsAuth) {
          scheduleMicrotask(reconnectNow);
        }
      }
    }
  }

  int _activeConnects = 0;

  void subscribe(String channel, {bool force = false}) {
    if (channel.isEmpty) return;
    final added = _channels.add(channel);
    if (_vanillaMux != null) {
      _vanillaMux!.subscribe(channel, force: force);
      return;
    }
    if ((added || force) && _ws != null && _phase == ConnectionPhase.connected) {
      _sendJson({'op': 'sub', 'channel': channel});
    }
  }

  void unsubscribe(String channel) {
    if (channel == 'host') return;
    final removed = _channels.remove(channel);
    if (_vanillaMux != null) {
      _vanillaMux!.unsubscribe(channel);
      return;
    }
    if (removed && _ws != null && _phase == ConnectionPhase.connected) {
      _sendJson({'op': 'unsub', 'channel': channel});
    }
  }

  void sendTerminalInput(String terminalId, String data) {
    if (_vanillaMux != null) {
      _vanillaMux!.sendTerminalInput(terminalId, data);
      return;
    }
    _sendJson({'op': 'term.input', 'terminalId': terminalId, 'data': data});
  }

  void sendTerminalResize(String terminalId, int cols, int rows) {
    if (_vanillaMux != null) {
      _vanillaMux!.sendTerminalResize(terminalId, cols, rows);
      return;
    }
    _sendJson({
      'op': 'term.resize',
      'terminalId': terminalId,
      'cols': cols,
      'rows': rows,
    });
  }

  void sendPing([String? id]) {
    if (_vanillaMux != null) return;
    _sendJson({'op': 'ping', if (id != null) 'id': id});
  }

  void pauseReconnect() {
    if (_vanillaMux != null) {
      _vanillaMux!.pauseReconnect();
      return;
    }
    _reconnectPaused = true;
    _pendingImmediateReconnect = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (_phase == ConnectionPhase.reconnecting && _activeConnects == 0) {
      _setPhase(ConnectionPhase.disconnected);
    }
  }

  void resumeReconnect() {
    if (_vanillaMux != null) {
      _vanillaMux!.resumeReconnect();
      return;
    }
    if (_disposed || _manualDisconnect) return;
    _reconnectPaused = false;
    reconnectNow();
  }

  /// Immediately wakes up a sleeping backoff reconnect (e.g. on network change or app resume)
  /// or checks liveness if currently connected.
  void reconnectNow() {
    if (_vanillaMux != null) {
      _vanillaMux!.reconnectNow();
      return;
    }
    if (_disposed || _manualDisconnect) return;
    _reconnectPaused = false;
    if (_activeConnects > 0) {
      // Remember that the caller wants an immediate retry if the in-flight connect aborts
      // (e.g. right after `resetConnectionPool()` on Android Wi-Fi <-> 5G handoff!).
      _pendingImmediateReconnect = true;
      return;
    }
    if (_phase == ConnectionPhase.connected && _ws != null) {
      unawaited(checkLiveness());
      return;
    }
    if (_reconnectTimer != null ||
        _phase == ConnectionPhase.reconnecting ||
        _phase == ConnectionPhase.disconnected ||
        _phase == ConnectionPhase.error) {
      _pendingImmediateReconnect = false;
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      _reconnectBackoff.reset();
      unawaited(connect().catchError((_) => const WelcomeInfo(
            bootId: '',
            currentSeq: 0,
            resumed: false,
            replayedCount: 0,
            heartbeatMs: 20000,
            pendingInteractions: [],
          )));
    }
  }

  /// Probe the live WebSocket for half-open / blackholed connections (e.g. after Android resume).
  /// Triggers immediate reconnect if no pong arrives within [timeout].
  Future<bool> checkLiveness({
    Duration timeout = const Duration(seconds: 6),
    bool force = false,
  }) async {
    if (_vanillaMux != null) {
      return _vanillaMux!.checkLiveness(timeout: timeout, force: force);
    }
    if (_disposed || _manualDisconnect) return false;
    // Never abort an in-flight handshake/reconnect or override an auth-rejected state!
    if (_phase == ConnectionPhase.connecting ||
        _phase == ConnectionPhase.reconnecting ||
        _phase == ConnectionPhase.needsAuth) {
      return false;
    }
    if (_ws == null || _phase != ConnectionPhase.connected) {
      unawaited(connect().catchError((_) => const WelcomeInfo(
            bootId: '',
            currentSeq: 0,
            resumed: false,
            replayedCount: 0,
            heartbeatMs: 20000,
            pendingInteractions: [],
          )));
      return false;
    }
    // If real traffic just arrived over this socket (< 2.5s ago), avoid risking a false timeout
    // during heavy local-engine turns or phone-control auto-return.
    if (!force &&
        _lastInboundAtMs > 0 &&
        (DateTime.now().millisecondsSinceEpoch - _lastInboundAtMs) < 2500) {
      return true;
    }
    final epoch = _connEpoch;
    // Coalesce concurrent probes; if this caller's shorter timeout expires while still on the
    // same epoch, tear down cleanly so UI never desynchronizes into permanent `reconnecting`!
    final existingProbe = _livenessProbe;
    if (existingProbe != null && !existingProbe.isCompleted) {
      final ok = await existingProbe.future.timeout(timeout, onTimeout: () => false);
      if (!ok && epoch == _connEpoch && !_disposed && !_manualDisconnect) {
        _handleDisconnect(epoch);
      }
      return ok;
    }
    final completer = Completer<bool>();
    final probeId = 'liveness-${DateTime.now().microsecondsSinceEpoch}';
    _livenessProbe = completer;
    _livenessProbeId = probeId;
    _livenessProbeRequirePong = force;
    sendPing(probeId);
    try {
      final ok = await completer.future.timeout(timeout, onTimeout: () => false);
      if (identical(_livenessProbe, completer)) {
        _livenessProbe = null;
        _livenessProbeId = null;
        _livenessProbeRequirePong = false;
      }
      if (!ok && epoch == _connEpoch && !_disposed && !_manualDisconnect) {
        _handleDisconnect(epoch);
      }
      return ok;
    } catch (_) {
      if (identical(_livenessProbe, completer)) {
        _livenessProbe = null;
        _livenessProbeId = null;
        _livenessProbeRequirePong = false;
      }
      return false;
    }
  }

  void _onRawMessage(dynamic raw) {
    if (raw is! String) return;
    _lastInboundAtMs = DateTime.now().millisecondsSinceEpoch;
    _missedHeartbeats = 0;
    _pongTimeoutTimer?.cancel();
    _pongTimeoutTimer = null;
    Map<String, dynamic> parsed;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      parsed = decoded;
    } catch (_) {
      return;
    }

    final frame = StreamFrame.fromJson(parsed);
    final probe = _livenessProbe;
    if (probe != null && !probe.isCompleted) {
      final expectedId = _livenessProbeId;
      final isMatchingPong = frame.op == 'pong' &&
          (expectedId == null || parsed['id'] == null || parsed['id'].toString() == expectedId);
      // For `force: true` resume probes, require the actual echoed `pong` so stale buffered OS
      // socket frames cannot falsely pass liveness on a half-open connection!
      if (!_livenessProbeRequirePong || isMatchingPong) {
        _livenessProbe = null;
        _livenessProbeId = null;
        _livenessProbeRequirePong = false;
        probe.complete(true);
      }
    }
    if (frame.op == 'welcome') {
      final welcome = WelcomeInfo.fromJson(parsed);
      _lastWelcome = welcome;
      _reconnectBackoff.reset();
      final isSameBoot = _lastBootId != null && _lastBootId == welcome.bootId;
      _lastBootId = welcome.bootId;
      _pendingReplayRemaining = 0;
      _pendingReplayTargetSeq = 0;
      if (!isSameBoot || !welcome.resumed) {
        _lastSeq = welcome.currentSeq;
        _lastAckedSeq = _lastSeq;
      } else if (welcome.replayedCount == 0 && welcome.currentSeq > _lastSeq) {
        _lastSeq = welcome.currentSeq;
      } else if (welcome.replayedCount > 0 && welcome.currentSeq > _lastSeq) {
        _pendingReplayRemaining = welcome.replayedCount;
        _pendingReplayTargetSeq = welcome.currentSeq;
      }
      // Reconcile channels subscribed/unsubscribed during `hello -> welcome` BEFORE notifying
      // `_setPhase(ConnectionPhase.connected)` so phase listeners never trigger duplicate `sub` frames!
      for (final ch in _channels) {
        if (!_sentHelloChannels.contains(ch)) {
          _sendJson({'op': 'sub', 'channel': ch});
        }
      }
      for (final ch in _sentHelloChannels) {
        if (!_channels.contains(ch)) {
          _sendJson({'op': 'unsub', 'channel': ch});
        }
      }
      _sentHelloChannels = Set<String>.of(_channels);
      _setPhase(ConnectionPhase.connected);
      if (!_welcomeController.isClosed) _welcomeController.add(welcome);
      final pending = _pendingWelcome;
      if (pending != null && !pending.isCompleted) {
        pending.complete(welcome);
      }
      _pendingWelcome = null;
      if (!_framesController.isClosed) _framesController.add(frame);
      return;
    }

    if (_phase == ConnectionPhase.connected && frame.op != 'error' && _reconnectBackoff.attempt > 0) {
      _reconnectBackoff.reset();
    }
    if (frame.seq != null && frame.seq! > _lastSeq) {
      _lastSeq = frame.seq!;
      if (_pendingReplayRemaining > 0) {
        _pendingReplayRemaining--;
        if (_pendingReplayRemaining == 0 && _pendingReplayTargetSeq > _lastSeq) {
          _lastSeq = _pendingReplayTargetSeq;
          _pendingReplayTargetSeq = 0;
        }
      }
      if (_lastSeq - _lastAckedSeq >= 20) {
        _lastAckedSeq = _lastSeq;
        _sendJson({'op': 'ack', 'seq': _lastSeq});
      }
    }
    if (!_framesController.isClosed) {
      _framesController.add(frame);
    }
  }

  void _startHeartbeat(int heartbeatMs) {
    _heartbeatTimer?.cancel();
    _pongTimeoutTimer?.cancel();
    _missedHeartbeats = 0;
    final epoch = _connEpoch;
    final periodMs = heartbeatMs.clamp(8000, 60000);
    final period = Duration(milliseconds: periodMs);
    // Keep pong deadline strictly shorter than heartbeat period so the next periodic tick
    // never cancels an unexpired pong timer on a blackholed socket!
    final pongTimeoutMs = (periodMs * 0.6).round().clamp(4000, 12000);
    // Keep follow-up retry timeout strictly below `periodMs - pongTimeoutMs` (with a safe floor)
    // so short heartbeat periods (e.g. 8s-12s) never cancel the retry timer on the next tick.
    final retryTimeoutMs = (periodMs - pongTimeoutMs - 500).clamp(1000, 5000);
    _heartbeatTimer = Timer.periodic(period, (_) {
      if (_phase == ConnectionPhase.connected && epoch == _connEpoch) {
        sendPing();
        _pongTimeoutTimer?.cancel();
        _pongTimeoutTimer = Timer(Duration(milliseconds: pongTimeoutMs), () {
          if (epoch != _connEpoch || _phase != ConnectionPhase.connected) return;
          final sinceLastInbound = DateTime.now().millisecondsSinceEpoch - _lastInboundAtMs;
          if (sinceLastInbound < pongTimeoutMs) {
            _missedHeartbeats = 0;
            return;
          }
          _missedHeartbeats++;
          // Require 2 consecutive missed heartbeats before tearing down the socket, arming a
          // crisp follow-up pong timer on retry so blackholed sockets drop promptly.
          if (_missedHeartbeats >= 2) {
            _handleDisconnect(epoch);
          } else {
            sendPing('retry-${DateTime.now().millisecondsSinceEpoch}');
            _pongTimeoutTimer?.cancel();
            _pongTimeoutTimer = Timer(Duration(milliseconds: retryTimeoutMs), () {
              if (epoch != _connEpoch || _phase != ConnectionPhase.connected) return;
              final sinceRetry = DateTime.now().millisecondsSinceEpoch - _lastInboundAtMs;
              if (sinceRetry >= retryTimeoutMs) {
                _handleDisconnect(epoch);
              }
            });
          }
        });
      }
    });
  }

  static final math.Random _jitterRng = math.Random();

  void _handleDisconnect(int epoch, {int? closeCode}) {
    if (epoch != _connEpoch) return;
    final effectiveCloseCode = closeCode ?? _ws?.closeCode;
    _connEpoch++;
    _closeCurrentSocket();
    final isRevoked = effectiveCloseCode == 4001 || effectiveCloseCode == 1008;
    final pending = _pendingWelcome;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(GbridgeException(
        status: isRevoked ? 401 : 0,
        code: isRevoked ? 'gbridge/unauthorized' : 'gbridge/ws_closed',
        message: isRevoked ? 'WebSocket authorization rejected' : 'WebSocket closed before welcome',
      ));
    }
    _pendingWelcome = null;
    if (_disposed || _manualDisconnect || _reconnectPaused) {
      _setPhase(ConnectionPhase.disconnected);
      return;
    }
    if (isRevoked) {
      _pendingImmediateReconnect = false;
      _setPhase(ConnectionPhase.needsAuth);
      return;
    }
    if (autoReconnect) {
      _setPhase(ConnectionPhase.reconnecting);
      if (_reconnectTimer == null) _scheduleReconnect();
    } else {
      _setPhase(ConnectionPhase.disconnected);
    }
  }

  void _scheduleReconnect({bool immediate = false}) {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (_reconnectPaused) {
      _setPhase(ConnectionPhase.disconnected);
      return;
    }
    final delay = immediate ? Duration.zero : _reconnectBackoff.nextDelay();
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (_disposed || _manualDisconnect) return;
      connect().catchError((_) => const WelcomeInfo(
            bootId: '',
            currentSeq: 0,
            resumed: false,
            replayedCount: 0,
            heartbeatMs: 20000,
            pendingInteractions: [],
          ));
    });
  }

  void _sendJson(Map<String, dynamic> payload) {
    final ws = _ws;
    if (ws == null) return;
    if (ws.readyState != WebSocket.open) {
      _handleDisconnect(_connEpoch);
      return;
    }
    try {
      ws.add(jsonEncode(payload));
    } catch (_) {
      _handleDisconnect(_connEpoch);
    }
  }

  void _setPhase(ConnectionPhase next) {
    if (_phase == next) return;
    _phase = next;
    if (!_phaseController.isClosed) {
      _phaseController.add(next);
    }
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    _reconnectPaused = false;
    _pendingImmediateReconnect = false;
    _connEpoch++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _pongTimeoutTimer?.cancel();
    _pongTimeoutTimer = null;
    final probe = _livenessProbe;
    _livenessProbe = null;
    if (probe != null && !probe.isCompleted) probe.complete(false);
    final pending = _pendingWelcome;
    _pendingWelcome = null;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(const GbridgeException(
        status: 0,
        code: 'gbridge/ws_closed',
        message: 'client disconnected',
      ));
    }
    if (_vanillaMux != null) {
      await _vanillaMux!.disconnect().timeout(
        const Duration(milliseconds: 300),
        onTimeout: () {},
      );
    }
    final oldSub = _wsSub;
    _wsSub = null;
    final oldWs = _ws;
    _ws = null;
    try {
      await oldSub?.cancel().timeout(
        const Duration(milliseconds: 150),
        onTimeout: () {},
      );
    } catch (_) {}
    if (oldWs != null) {
      try {
        oldWs.pingInterval = null;
      } catch (_) {}
      try {
        await oldWs
            .close(WebSocketStatus.normalClosure, 'client disconnect')
            .timeout(const Duration(milliseconds: 300), onTimeout: () => null);
      } catch (_) {}
    }
    _setPhase(ConnectionPhase.disconnected);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _muxFramesSub?.cancel();
    await _muxPhasesSub?.cancel();
    await _muxWelcomesSub?.cancel();
    if (_vanillaMux != null) {
      await _vanillaMux!.dispose();
      _vanillaMux = null;
    }
    await disconnect();
    await _framesController.close();
    await _phaseController.close();
    await _welcomeController.close();
  }
}
