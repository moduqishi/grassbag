import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';

import 'agent_kernel_client.dart';
import 'models.dart';
import 'raw_ws.dart';
import 'reconnect_backoff.dart';
import 'reload_response.dart';
import 'vanilla_mux.dart';

/// Browser Fetch + WebSocket transport for Flutter Web (`dart:js_interop`),
/// allowing Flutter Web to connect live to any local/remote DSH + `dsh-gbridge` host.
class GbridgeHttpTransport {
  GbridgeHttpTransport(
    this.endpoint, {
    Duration? timeout,
    bool allowBadCertificates = false,
    void Function(String cookieHeader)? onCookieUpdated,
  })  : timeout = timeout ?? const Duration(seconds: 25),
        _onCookieUpdated = onCookieUpdated,
        _activePairCode = endpoint.pairCode;

  final HostEndpoint endpoint;
  final Duration timeout;
  void Function(String cookieHeader)? _onCookieUpdated;
  String? _activePairCode;
  Future<bool>? _authExchangeFuture;
  bool _closed = false;

  String? get cookieHeader => null;
  String? get activePairCode => _activePairCode;
  void Function(String cookieHeader)? get onCookieUpdated => _onCookieUpdated;
  void setOnCookieUpdated(void Function(String cookieHeader)? callback) {
    _onCookieUpdated = callback;
  }

  void clearPairCode() {
    _activePairCode = null;
  }

  void setCookieHeader(String? cookie) {}
  void evictDshAuthCookies() {}
  void resetConnectionPool() {}

  Future<String?> probeDshSseVersion({Duration timeout = const Duration(seconds: 4)}) async {
    return null;
  }

  Future<GbridgeRawWebSocket> openRawWebSocket(String path) async {
    final token = endpoint.token;
    var cookieReady = false;
    if (token != null && token.isNotEmpty) {
      final exchanged = await exchangeAuthToken();
      final baseOrigin = endpoint.baseUri?.origin;
      final pageOrigin = (() {
        try {
          final loc = globalContext.getProperty<JSObject?>('location'.toJS);
          final orig = loc?.getProperty<JSAny?>('origin'.toJS);
          return (orig != null && orig.isA<JSString>()) ? (orig as JSString).toDart : null;
        } catch (_) {
          return null;
        }
      })();
      cookieReady = exchanged && baseOrigin != null && pageOrigin != null && baseOrigin == pageOrigin;
    }
    var wsUri = endpoint.resolveWsUri(path);
    if (!cookieReady && token != null && token.isNotEmpty) {
      wsUri = wsUri.replace(queryParameters: {...wsUri.queryParameters, 'token': token});
    }
    final ctor = globalContext.getProperty<JSFunction>('WebSocket'.toJS);
    final ws = ctor.callAsConstructor<JSObject>(wsUri.toString().toJS);
    final openCompleter = Completer<void>();
    void clearHandshakeHandlers() {
      try {
        ws.setProperty('onopen'.toJS, null);
        ws.setProperty('onerror'.toJS, null);
        ws.setProperty('onclose'.toJS, null);
      } catch (_) {}
    }
    ws.setProperty(
      'onopen'.toJS,
      ((JSAny? _) {
        if (!openCompleter.isCompleted) openCompleter.complete();
      }).toJS,
    );
    ws.setProperty(
      'onerror'.toJS,
      ((JSAny? _) {
        if (!openCompleter.isCompleted) {
          openCompleter.completeError(const GbridgeException(
            status: 0,
            code: 'gbridge/ws_open_failed',
            message: 'WebSocket connection failed',
          ));
        }
      }).toJS,
    );
    ws.setProperty(
      'onclose'.toJS,
      ((JSObject? ev) {
        if (!openCompleter.isCompleted) {
          final codeAny = ev?.getProperty<JSAny?>('code'.toJS);
          final code = (codeAny != null && codeAny.isA<JSNumber>()) ? (codeAny as JSNumber).toDartInt : null;
          final authErr = code == 4001 || code == 1008;
          openCompleter.completeError(GbridgeException(
            status: authErr ? 401 : 0,
            code: authErr ? 'gbridge/unauthorized' : 'gbridge/ws_closed',
            message: authErr ? 'WebSocket authorization rejected' : 'WebSocket closed during handshake',
          ));
        }
      }).toJS,
    );
    try {
      await openCompleter.future.timeout(timeout);
      clearHandshakeHandlers();
    } catch (err) {
      clearHandshakeHandlers();
      try {
        ws.callMethod('close'.toJS);
      } catch (_) {}
      // Browsers mask HTTP 401/403 WS upgrade rejections behind opaque `onerror`.
      // Probe an authenticated HTTP endpoint so Vanilla Direct Mode surfaces `needsAuth` instead of looping!
      if (err is GbridgeException && err.status == 0) {
        try {
          final probeUri = endpoint.resolveHttpUri('/api/settings/describe');
          final probeInit = JSObject();
          probeInit.setProperty('method'.toJS, 'POST'.toJS);
          probeInit.setProperty('credentials'.toJS, _credentialsModeFor(probeUri).toJS);
          final probeHeaders = JSObject();
          probeHeaders.setProperty('Content-Type'.toJS, 'application/json'.toJS);
          for (final e in buildAuthHeaders().entries) {
            probeHeaders.setProperty(e.key.toJS, e.value.toJS);
          }
          probeInit.setProperty('headers'.toJS, probeHeaders);
          probeInit.setProperty('body'.toJS, '{"type":"client-request","method":"settings/describe","payload":{"args":{}}}'.toJS);
          final probeFetched = await _fetchWithAbort(
            probeUri,
            probeInit,
            timeoutOverride: const Duration(seconds: 4),
          );
          final probeStatus = (probeFetched.response.getProperty<JSNumber>('status'.toJS)).toDartInt;
          _abortQuietly(probeFetched.abortCtrl);
          if (probeStatus == 401 || probeStatus == 403) {
            throw GbridgeException(
              status: probeStatus,
              code: 'gbridge/unauthorized',
              message: 'WebSocket authorization rejected (HTTP $probeStatus)',
            );
          }
        } on GbridgeException {
          rethrow;
        } catch (_) {}
      }
      rethrow;
    }
    return _WebRawWebSocket(ws);
  }

  static const GbridgeException _requestCancelledError = GbridgeException(
    status: 0,
    code: 'gbridge/cancelled',
    message: 'request cancelled',
  );

  static Future<T> _raceWithCancel<T>(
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

  Future<({JSObject response, JSObject? abortCtrl, DateTime deadline})> _fetchWithAbort(
    Uri uri,
    JSObject init, {
    Duration? timeoutOverride,
    Future<void>? cancelSignal,
  }) async {
    final budget = timeoutOverride ?? timeout;
    final deadline = DateTime.now().add(budget);
    JSObject? abortCtrl;
    try {
      final ctor = globalContext.getProperty<JSAny?>('AbortController'.toJS);
      if (ctor != null && ctor.isA<JSFunction>()) {
        abortCtrl = (ctor as JSFunction).callAsConstructor<JSObject>();
        init.setProperty('signal'.toJS, abortCtrl.getProperty<JSAny?>('signal'.toJS));
      }
    } catch (_) {}
    var cancelled = false;
    var settled = false;
    void triggerCancel() {
      if (settled || cancelled) return;
      cancelled = true;
      _abortQuietly(abortCtrl);
    }
    if (cancelSignal != null) {
      unawaited(cancelSignal.then((_) => triggerCancel(), onError: (_) => triggerCancel()));
    }
    try {
      final fetchFuture = globalContext
          .callMethod<JSPromise<JSObject>>('fetch'.toJS, uri.toString().toJS, init)
          .toDart
          .timeout(budget);
      final response = await _raceWithCancel(
        fetchFuture,
        cancelSignal,
        isCancelled: () => cancelled,
        onCancel: triggerCancel,
      );
      if (cancelled) {
        _abortQuietly(abortCtrl);
        throw _requestCancelledError;
      }
      return (response: response, abortCtrl: abortCtrl, deadline: deadline);
    } on TimeoutException {
      _abortQuietly(abortCtrl);
      rethrow;
    } catch (_) {
      if (cancelled) {
        _abortQuietly(abortCtrl);
        throw _requestCancelledError;
      }
      rethrow;
    } finally {
      settled = true;
    }
  }

  /// Default safety cap for JSON API responses (16 MiB).
  static const int defaultMaxJsonBytes = 16 * 1024 * 1024;

  /// Default safety cap for binary responses (64 MiB).
  static const int defaultMaxBytes = 64 * 1024 * 1024;

  static void _abortQuietly(JSObject? abortCtrl) {
    try {
      abortCtrl?.callMethod<JSAny?>('abort'.toJS);
    } catch (_) {}
  }

  static int? _parseContentLength(JSObject response) {
    try {
      final headers = response.getProperty<JSObject?>('headers'.toJS);
      final raw = headers?.callMethod<JSAny?>('get'.toJS, 'content-length'.toJS);
      if (raw != null && raw.isA<JSString>()) {
        return int.tryParse((raw as JSString).toDart.trim());
      }
    } catch (_) {}
    return null;
  }

  static Future<Uint8List> _readResponseBytesBounded(
    JSObject response,
    JSObject? abortCtrl,
    DateTime deadline,
    int maxBytes, {
    Future<void>? cancelSignal,
  }) async {
    final declared = _parseContentLength(response);
    if (declared != null && declared > maxBytes) {
      _abortQuietly(abortCtrl);
      throw GbridgeException(
        status: 413,
        code: 'gbridge/response_too_large',
        message: 'HTTP response exceeds $maxBytes bytes safety limit',
      );
    }
    JSObject? reader;
    try {
      final body = response.getProperty<JSObject?>('body'.toJS);
      if (body != null) {
        final getReader = body.getProperty<JSAny?>('getReader'.toJS);
        if (getReader != null && getReader.isA<JSFunction>()) {
          reader = body.callMethod<JSObject>('getReader'.toJS);
        }
      }
    } catch (_) {
      reader = null;
    }
    var cancelled = false;
    var settled = false;
    void triggerCancel() {
      if (settled || cancelled) return;
      cancelled = true;
      try {
        reader?.callMethod<JSAny?>('cancel'.toJS);
      } catch (_) {}
      _abortQuietly(abortCtrl);
    }
    if (cancelSignal != null) {
      unawaited(cancelSignal.then((_) => triggerCancel(), onError: (_) => triggerCancel()));
    }
    if (reader != null) {
      final builder = BytesBuilder(copy: false);
      var total = 0;
      try {
        while (true) {
          if (cancelled) throw _requestCancelledError;
          final step = await _raceWithCancel(
            reader
                .callMethod<JSPromise<JSObject>>('read'.toJS)
                .toDart
                .timeout(_remainingFor(deadline)),
            cancelSignal,
            isCancelled: () => cancelled,
            onCancel: triggerCancel,
          );
          final doneAny = step.getProperty<JSAny?>('done'.toJS);
          if (doneAny != null && doneAny.isA<JSBoolean>() && (doneAny as JSBoolean).toDart) {
            break;
          }
          final valAny = step.getProperty<JSAny?>('value'.toJS);
          if (valAny != null && valAny.isA<JSUint8Array>()) {
            final chunk = (valAny as JSUint8Array).toDart;
            total += chunk.length;
            if (total > maxBytes) {
              try {
                reader.callMethod<JSAny?>('cancel'.toJS);
              } catch (_) {}
              _abortQuietly(abortCtrl);
              throw GbridgeException(
                status: 413,
                code: 'gbridge/response_too_large',
                message: 'HTTP response exceeds $maxBytes bytes safety limit',
              );
            }
            builder.add(chunk);
          }
        }
        return builder.takeBytes();
      } on TimeoutException {
        try {
          reader.callMethod<JSAny?>('cancel'.toJS);
        } catch (_) {}
        _abortQuietly(abortCtrl);
        rethrow;
      } catch (_) {
        if (cancelled) {
          try {
            reader.callMethod<JSAny?>('cancel'.toJS);
          } catch (_) {}
          _abortQuietly(abortCtrl);
          throw _requestCancelledError;
        }
        rethrow;
      } finally {
        settled = true;
      }
    }
    try {
      if (cancelled) throw _requestCancelledError;
      final buf = await _raceWithCancel(
        response
            .callMethod<JSPromise<JSArrayBuffer>>('arrayBuffer'.toJS)
            .toDart
            .timeout(_remainingFor(deadline)),
        cancelSignal,
        isCancelled: () => cancelled,
        onCancel: triggerCancel,
      );
      final bytes = buf.toDart.asUint8List();
      if (bytes.length > maxBytes) {
        throw GbridgeException(
          status: 413,
          code: 'gbridge/response_too_large',
          message: 'HTTP response exceeds $maxBytes bytes safety limit',
        );
      }
      return bytes;
    } on TimeoutException {
      _abortQuietly(abortCtrl);
      rethrow;
    } catch (_) {
      if (cancelled) {
        _abortQuietly(abortCtrl);
        throw _requestCancelledError;
      }
      rethrow;
    } finally {
      settled = true;
    }
  }

  static Duration _remainingFor(DateTime deadline) {
    final rem = deadline.difference(DateTime.now());
    return rem > const Duration(milliseconds: 500) ? rem : const Duration(milliseconds: 500);
  }

  static bool _shouldRetry503Text(String text, String method) {
    final m = method.toUpperCase();
    if (m != 'GET' && m != 'HEAD') return isPreDispatchReload(text);
    return text.contains('gbridge/reloading');
  }

  Future<bool> exchangeAuthToken([String? tokenOverride]) {
    final token = tokenOverride ?? endpoint.token;
    if (token == null || token.isEmpty || endpoint.isUnixSocket) {
      return Future.value(false);
    }
    if (tokenOverride == null && _authExchangeFuture != null) {
      return _authExchangeFuture!;
    }
    Future<bool> run() async {
      _lastAuthErrorCode = null;
      try {
        final pairCode = _activePairCode?.trim();
        final uri = endpoint.resolveHttpUri('/', {
          'token': token,
          if (pairCode != null && pairCode.isNotEmpty) 'p': pairCode,
        });
        final init = JSObject();
        init.setProperty('method'.toJS, 'GET'.toJS);
        init.setProperty('credentials'.toJS, 'include'.toJS);
        final fetched = await _fetchWithAbort(uri, init);
        final status = (fetched.response.getProperty<JSNumber>('status'.toJS)).toDartInt;
        if (status == 401 || status == 403) {
          try {
            final headersObj = fetched.response.getProperty<JSObject?>('headers'.toJS);
            final errHdr = headersObj?.callMethod<JSAny?>('get'.toJS, 'x-gbridge-error'.toJS);
            if (errHdr != null && errHdr.isA<JSString>()) {
              final v = (errHdr as JSString).toDart.trim();
              if (v.isNotEmpty) _lastAuthErrorCode = v;
            }
          } catch (_) {}
        }
        _abortQuietly(fetched.abortCtrl);
        return status >= 200 && status < 400;
      } catch (_) {
        return false;
      }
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

  String? _lastAuthErrorCode;

  /// Optional structured auth error code reported during token exchange (e.g. `gbridge/pairing_code_expired`).
  String? get lastAuthErrorCode => _lastAuthErrorCode;

  String _credentialsModeFor(Uri targetUri, {bool forceInclude = false}) {
    if (forceInclude) return 'include';
    try {
      final loc = globalContext.getProperty<JSObject?>('location'.toJS);
      final pageOrigin = loc?.getProperty<JSString?>('origin'.toJS)?.toDart.toLowerCase();
      if (pageOrigin != null && pageOrigin.isNotEmpty) {
        final targetOrigin = targetUri.origin.toLowerCase();
        if (targetOrigin == pageOrigin) {
          return 'include';
        }
      }
    } catch (_) {}
    // Cross-origin `/gbridge/*` requests with an explicit Bearer token use `omit` so standard
    // loopback/proxy CORS without `Access-Control-Allow-Credentials: true` succeeds cleanly,
    // while Vanilla Direct Mode `/api/*` RPCs keep `include` so DSH session cookies are sent.
    if (endpoint.token != null &&
        endpoint.token!.isNotEmpty &&
        targetUri.path.contains('/gbridge/')) {
      return 'omit';
    }
    return 'include';
  }

  Map<String, String> buildAuthHeaders() {
    final headers = <String, String>{};
    if (endpoint.token != null && endpoint.token!.isNotEmpty) {
      headers['Authorization'] = 'Bearer ${endpoint.token}';
    }
    return headers;
  }

  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
    Duration? timeoutOverride,
  }) =>
      requestJsonCancellable(
        method,
        path,
        query: query,
        body: body,
        retryAuth: retryAuth,
        reloadRetryAttempt: reloadRetryAttempt,
        timeoutOverride: timeoutOverride,
      );

  Future<Map<String, dynamic>> requestJsonCancellable(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
    Duration? timeoutOverride,
    Future<void>? cancelSignal,
  }) async {
    if (_closed) {
      throw const GbridgeException(
        status: 0,
        code: 'gbridge/client_closed',
        message: 'transport is closed',
      );
    }
    if (endpoint.isUnixSocket) {
      throw const GbridgeException(
        status: 503,
        code: 'gbridge/unix_socket_unsupported_on_web',
        message: 'Unix Domain Socket is only available on native Android/Desktop hosts.',
      );
    }

    final uri = endpoint.resolveHttpUri(path, query);
    final headersObj = JSObject();
    headersObj.setProperty('Accept'.toJS, 'application/json'.toJS);
    for (final e in buildAuthHeaders().entries) {
      headersObj.setProperty(e.key.toJS, e.value.toJS);
    }

    final init = JSObject();
    init.setProperty('method'.toJS, method.toJS);
    init.setProperty('credentials'.toJS, _credentialsModeFor(uri).toJS);
    if (body != null) {
      headersObj.setProperty('Content-Type'.toJS, 'application/json'.toJS);
      init.setProperty('body'.toJS, jsonEncode(body).toJS);
    }
    init.setProperty('headers'.toJS, headersObj);

    final fetched = await _fetchWithAbort(
      uri,
      init,
      timeoutOverride: timeoutOverride,
      cancelSignal: cancelSignal,
    );
    final response = fetched.response;
    final status = (response.getProperty<JSNumber>('status'.toJS)).toDartInt;
    if (status == 401 && retryAuth && (endpoint.token?.isNotEmpty ?? false)) {
      String errBody = '';
      try {
        errBody = (await _raceWithCancel(
          response
              .callMethod<JSPromise<JSString>>('text'.toJS)
              .toDart
              .timeout(const Duration(seconds: 3)),
          cancelSignal,
          onCancel: () => _abortQuietly(fetched.abortCtrl),
        ))
            .toDart;
      } on GbridgeException catch (e) {
        if (e.isCancelled) rethrow;
      } catch (_) {}
      _abortQuietly(fetched.abortCtrl);
      final exchanged = await _raceWithCancel(exchangeAuthToken(), cancelSignal);
      if (_closed) {
        throw const GbridgeException(
          status: 0,
          code: 'gbridge/client_closed',
          message: 'transport is closed',
        );
      }
      if (exchanged) {
        return requestJsonCancellable(
          method,
          path,
          query: query,
          body: body,
          retryAuth: false,
          reloadRetryAttempt: reloadRetryAttempt,
          timeoutOverride: timeoutOverride,
          cancelSignal: cancelSignal,
        );
      }
      _throwTextError(401, errBody);
    }
    final bytes = await _readResponseBytesBounded(
      response,
      fetched.abortCtrl,
      fetched.deadline,
      defaultMaxJsonBytes,
      cancelSignal: cancelSignal,
    );
    final text = utf8.decode(bytes, allowMalformed: true);
    if (status == 503 && reloadRetryAttempt < 4 && _shouldRetry503Text(text, method)) {
      const delaysMs = <int>[220, 420, 700, 1100];
      await _raceWithCancel(
        Future<void>.delayed(Duration(milliseconds: delaysMs[reloadRetryAttempt])),
        cancelSignal,
      );
      if (_closed) {
        throw const GbridgeException(
          status: 0,
          code: 'gbridge/client_closed',
          message: 'transport is closed',
        );
      }
      return requestJsonCancellable(
        method,
        path,
        query: query,
        body: body,
        retryAuth: retryAuth,
        reloadRetryAttempt: reloadRetryAttempt + 1,
        timeoutOverride: timeoutOverride,
        cancelSignal: cancelSignal,
      );
    }

    if (status >= 400) {
      _throwTextError(status, text);
    }
    if (text.trim().isEmpty) return const <String, dynamic>{};
    final trimmed = text.trimLeft();
    if (trimmed.startsWith('<!doctype') ||
        trimmed.startsWith('<!DOCTYPE') ||
        trimmed.startsWith('<html') ||
        trimmed.startsWith('<HTML')) {
      throw GbridgeException(
        status: status,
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
        status: status,
        code: 'gbridge/invalid_json',
        message: '响应体不是合法的 JSON 格式: ${e.message}',
      );
    }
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
    if (_closed) {
      throw const GbridgeException(
        status: 0,
        code: 'gbridge/client_closed',
        message: 'transport is closed',
      );
    }
    if (endpoint.isUnixSocket) {
      throw const GbridgeException(
        status: 503,
        code: 'gbridge/unix_socket_unsupported_on_web',
        message: 'Unix Domain Socket is only available on native Android/Desktop hosts.',
      );
    }

    final uri = endpoint.resolveHttpUri(path, query);
    final headersObj = JSObject();
    for (final e in buildAuthHeaders().entries) {
      headersObj.setProperty(e.key.toJS, e.value.toJS);
    }
    final init = JSObject();
    init.setProperty('method'.toJS, method.toJS);
    init.setProperty('credentials'.toJS, _credentialsModeFor(uri).toJS);
    if (bodyBytes != null) {
      headersObj.setProperty('Content-Type'.toJS, (contentType ?? 'application/octet-stream').toJS);
      init.setProperty('body'.toJS, bodyBytes.toJS);
    }
    init.setProperty('headers'.toJS, headersObj);

    final fetched = await _fetchWithAbort(uri, init);
    final response = fetched.response;
    final status = (response.getProperty<JSNumber>('status'.toJS)).toDartInt;
    if (status == 401 && retryAuth && (endpoint.token?.isNotEmpty ?? false)) {
      String errBody = '';
      try {
        errBody = (await response
                .callMethod<JSPromise<JSString>>('text'.toJS)
                .toDart
                .timeout(const Duration(seconds: 3)))
            .toDart;
      } catch (_) {}
      _abortQuietly(fetched.abortCtrl);
      final exchanged = await exchangeAuthToken();
      if (_closed) {
        throw const GbridgeException(
          status: 0,
          code: 'gbridge/client_closed',
          message: 'transport is closed',
        );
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
      _throwTextError(401, errBody);
    }
    if (status >= 400) {
      String text;
      try {
        text = (await response
                .callMethod<JSPromise<JSString>>('text'.toJS)
                .toDart
                .timeout(_remainingFor(fetched.deadline)))
            .toDart;
      } on TimeoutException {
        _abortQuietly(fetched.abortCtrl);
        rethrow;
      }
      if (status == 503 && reloadRetryAttempt < 4 && _shouldRetry503Text(text, method)) {
        const delaysMs = <int>[220, 420, 700, 1100];
        await Future<void>.delayed(Duration(milliseconds: delaysMs[reloadRetryAttempt]));
        if (_closed) {
          throw const GbridgeException(
            status: 0,
            code: 'gbridge/client_closed',
            message: 'transport is closed',
          );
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
      _throwTextError(status, text);
    }
    return _readResponseBytesBounded(
      response,
      fetched.abortCtrl,
      fetched.deadline,
      maxBytes,
    );
  }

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
    if (endpoint.isUnixSocket) {
      throw const GbridgeException(
        status: 503,
        code: 'gbridge/unix_socket_unsupported_on_web',
        message: 'Unix Domain Socket is only available on native Android/Desktop hosts.',
      );
    }

    var cancelled = false;
    var finished = false;
    JSObject? activeAbortCtrl;
    JSObject? activeReader;

    void abortActiveTransfer() {
      try {
        activeReader?.callMethod<JSAny?>('cancel'.toJS);
      } catch (_) {}
      _abortQuietly(activeAbortCtrl);
    }

    void triggerCancel() {
      if (finished || cancelled) return;
      cancelled = true;
      abortActiveTransfer();
    }

    if (cancelSignal != null) {
      unawaited(cancelSignal.then((_) => triggerCancel(), onError: (_) => triggerCancel()));
    }

    final uri = endpoint.resolveHttpUri(path, query);
    final headersObj = JSObject();
    for (final e in buildAuthHeaders().entries) {
      headersObj.setProperty(e.key.toJS, e.value.toJS);
    }
    final init = JSObject();
    init.setProperty('method'.toJS, method.toJS);
    init.setProperty('credentials'.toJS, _credentialsModeFor(uri).toJS);
    if (bodyBytes != null) {
      headersObj.setProperty('Content-Type'.toJS, (contentType ?? 'application/octet-stream').toJS);
      init.setProperty('body'.toJS, bodyBytes.toJS);
    }
    init.setProperty('headers'.toJS, headersObj);

    try {
      final fetched = await _fetchWithAbort(
        uri,
        init,
        cancelSignal: cancelSignal,
      );
      activeAbortCtrl = fetched.abortCtrl;
      if (cancelled || _closed) {
        abortActiveTransfer();
        throw _closed
            ? const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed')
            : const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled');
      }
      final response = fetched.response;
      final status = (response.getProperty<JSNumber>('status'.toJS)).toDartInt;
      if (status == 401 && retryAuth && (endpoint.token?.isNotEmpty ?? false)) {
        String errBody = '';
        try {
          errBody = (await _raceWithCancel(
            response
                .callMethod<JSPromise<JSString>>('text'.toJS)
                .toDart
                .timeout(const Duration(seconds: 3)),
            cancelSignal,
            isCancelled: () => cancelled,
            onCancel: triggerCancel,
          ))
              .toDart;
        } on GbridgeException catch (e) {
          if (e.isCancelled) rethrow;
        } catch (_) {}
        _abortQuietly(fetched.abortCtrl);
        final exchanged = await _raceWithCancel(
          exchangeAuthToken(),
          cancelSignal,
          isCancelled: () => cancelled,
          onCancel: triggerCancel,
        );
        if (_closed) {
          throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
        }
        if (cancelled) {
          throw const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled');
        }
        if (exchanged) {
          finished = true;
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
        _throwTextError(401, errBody);
      }
      if (status >= 400) {
        String text;
        try {
          text = (await _raceWithCancel(
            response
                .callMethod<JSPromise<JSString>>('text'.toJS)
                .toDart
                .timeout(_remainingFor(fetched.deadline)),
            cancelSignal,
            isCancelled: () => cancelled,
            onCancel: triggerCancel,
          ))
              .toDart;
        } on TimeoutException {
          _abortQuietly(fetched.abortCtrl);
          rethrow;
        }
        if (status == 503 && reloadRetryAttempt < 4 && _shouldRetry503Text(text, method)) {
          const delaysMs = <int>[220, 420, 700, 1100];
          await _raceWithCancel(
            Future<void>.delayed(Duration(milliseconds: delaysMs[reloadRetryAttempt])),
            cancelSignal,
            isCancelled: () => cancelled,
            onCancel: triggerCancel,
          );
          if (_closed) {
            throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
          }
          if (cancelled) {
            throw const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled');
          }
          finished = true;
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
        _throwTextError(status, text);
      }

      final declared = _parseContentLength(response);
      if (maxBytes != null && declared != null && declared > maxBytes) {
        _abortQuietly(fetched.abortCtrl);
        throw GbridgeException(
          status: 413,
          code: 'gbridge/response_too_large',
          message: 'HTTP response exceeds $maxBytes bytes safety limit',
        );
      }

      JSObject? reader;
      try {
        final body = response.getProperty<JSObject?>('body'.toJS);
        if (body != null) {
          final getReader = body.getProperty<JSAny?>('getReader'.toJS);
          if (getReader != null && getReader.isA<JSFunction>()) {
            reader = body.callMethod<JSObject>('getReader'.toJS);
          }
        }
      } catch (_) {
        reader = null;
      }

      var received = 0;
      if (reader != null) {
        activeReader = reader;
        while (true) {
          if (cancelled || _closed) {
            abortActiveTransfer();
            throw _closed
                ? const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed')
                : const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled');
          }
          final step = await _raceWithCancel(
            reader
                .callMethod<JSPromise<JSObject>>('read'.toJS)
                .toDart
                .timeout(timeout),
            cancelSignal,
            isCancelled: () => cancelled,
            onCancel: triggerCancel,
          );
          if (cancelled || _closed) {
            abortActiveTransfer();
            throw _closed
                ? const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed')
                : const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled');
          }
          final doneAny = step.getProperty<JSAny?>('done'.toJS);
          if (doneAny != null && doneAny.isA<JSBoolean>() && (doneAny as JSBoolean).toDart) {
            break;
          }
          final valAny = step.getProperty<JSAny?>('value'.toJS);
          if (valAny != null && valAny.isA<JSUint8Array>()) {
            final chunk = (valAny as JSUint8Array).toDart;
            received += chunk.length;
            if (maxBytes != null && received > maxBytes) {
              abortActiveTransfer();
              throw GbridgeException(
                status: 413,
                code: 'gbridge/response_too_large',
                message: 'HTTP response exceeds $maxBytes bytes safety limit',
              );
            }
            sink.add(chunk);
            onProgress?.call(received, declared);
          }
        }
      } else {
        final bytes = await _readResponseBytesBounded(
          response,
          fetched.abortCtrl,
          fetched.deadline,
          maxBytes ?? defaultMaxBytes,
          cancelSignal: cancelSignal,
        );
        if (cancelled || _closed) {
          abortActiveTransfer();
          throw _closed
              ? const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed')
              : const GbridgeException(status: 0, code: 'gbridge/cancelled', message: 'download cancelled');
        }
        received = bytes.length;
        sink.add(bytes);
        onProgress?.call(received, declared ?? received);
      }

      if (closeSink) {
        try {
          sink.close();
        } catch (_) {}
      }
      return received;
    } on TimeoutException {
      abortActiveTransfer();
      rethrow;
    } catch (_) {
      abortActiveTransfer();
      if (cancelled || _closed) {
        throw _closed
            ? const GbridgeException(
                status: 0,
                code: 'gbridge/client_closed',
                message: 'transport is closed',
              )
            : const GbridgeException(
                status: 0,
                code: 'gbridge/cancelled',
                message: 'download cancelled',
              );
      }
      rethrow;
    } finally {
      finished = true;
    }
  }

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
    if (_closed) {
      throw const GbridgeException(status: 0, code: 'gbridge/client_closed', message: 'transport is closed');
    }
    final uri = endpoint.resolveHttpUri(path, query, rawQuery);
    final headersObj = JSObject();
    for (final e in buildAuthHeaders().entries) {
      headersObj.setProperty(e.key.toJS, e.value.toJS);
    }
    final init = JSObject();
    init.setProperty('method'.toJS, method.toJS);
    init.setProperty('credentials'.toJS, _credentialsModeFor(uri).toJS);
    if (bodyBytes != null) {
      headersObj.setProperty('Content-Type'.toJS, (contentType ?? 'application/octet-stream').toJS);
      init.setProperty('body'.toJS, bodyBytes.toJS);
    }
    init.setProperty('headers'.toJS, headersObj);
    final fetched = await _fetchWithAbort(uri, init);
    final response = fetched.response;
    final status = (response.getProperty<JSNumber>('status'.toJS)).toDartInt;
    if (status == 401 && retryAuth && (endpoint.token?.isNotEmpty ?? false)) {
      _abortQuietly(fetched.abortCtrl);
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
    String ct = 'application/octet-stream';
    String? upstreamLoc;
    try {
      final headersRes = response.getProperty<JSObject?>('headers'.toJS);
      final ctVal = headersRes?.callMethod<JSAny?>('get'.toJS, 'content-type'.toJS);
      if (ctVal != null && ctVal.isA<JSString>()) ct = (ctVal as JSString).toDart;
      final locVal = headersRes?.callMethod<JSAny?>('get'.toJS, 'x-gbridge-upstream-location'.toJS);
      if (locVal != null && locVal.isA<JSString>()) upstreamLoc = (locVal as JSString).toDart;
    } catch (_) {}
    final bytes = await _readResponseBytesBounded(
      response,
      fetched.abortCtrl,
      fetched.deadline,
      maxBytes,
    );
    if (status == 503 && reloadRetryAttempt < 4) {
      final previewText = utf8.decode(
        bytes.length > 512 ? bytes.sublist(0, 512) : bytes,
        allowMalformed: true,
      );
      if (_shouldRetry503Text(previewText, method)) {
        const delaysMs = <int>[220, 420, 700, 1100];
        await Future<void>.delayed(Duration(milliseconds: delaysMs[reloadRetryAttempt]));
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
    }
    return PreviewHttpResult(
      statusCode: status,
      contentType: ct,
      bytes: bytes,
      upstreamLocation: upstreamLoc,
    );
  }

  Never _throwTextError(int status, String text) {
    String code = 'gbridge/http_$status';
    String message = 'HTTP $status';
    Object? details;
    if (text.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(text);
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
        message = text.trim();
      }
    }
    throw GbridgeException(status: status, code: code, message: message, details: details);
  }

  void close({bool force = false}) {
    _closed = true;
  }
}

class _WebRawWebSocket implements GbridgeRawWebSocket {
  _WebRawWebSocket(this._ws) {
    _ws.setProperty(
      'onmessage'.toJS,
      ((JSObject event) {
        final data = event.getProperty<JSAny?>('data'.toJS);
        if (data != null && data.isA<JSString>() && !_messages.isClosed) {
          _messages.add((data as JSString).toDart);
        }
      }).toJS,
    );
    _ws.setProperty(
      'onerror'.toJS,
      ((JSAny? _) {
        final rsAny = _ws.getProperty<JSAny?>('readyState'.toJS);
        final readyState = (rsAny != null && rsAny.isA<JSNumber>()) ? (rsAny as JSNumber).toDartInt : 3;
        if (readyState == 3 && !_messages.isClosed) {
          unawaited(_messages.close());
        }
        if (!_done.isCompleted) _done.complete();
      }).toJS,
    );
    _ws.setProperty(
      'onclose'.toJS,
      ((JSAny? _) {
        if (!_messages.isClosed) unawaited(_messages.close());
        if (!_done.isCompleted) _done.complete();
      }).toJS,
    );
  }

  final JSObject _ws;
  final _messages = StreamController<String>.broadcast();
  final _done = Completer<void>();

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<void> get done => _done.future;

  @override
  void sendText(String text) {
    try {
      _ws.callMethod<JSAny?>('send'.toJS, text.toJS);
    } catch (_) {}
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    try {
      _ws.callMethod<JSAny?>('close'.toJS, (code ?? 1000).toJS, (reason ?? 'closed').toJS);
    } catch (_) {}
    if (!_messages.isClosed) await _messages.close();
    if (!_done.isCompleted) _done.complete();
  }
}

class GbridgeStreamClient implements AgentKernelStream {
  GbridgeStreamClient(
    this._transport, {
    this.wsPath = '/gbridge/v1/stream',
    this.clientId = 'grassbag-web',
    this.coalesceMs = 16,
    this.toolOutputCoalesceMs = 100,
    this.autoReconnect = true,
    math.Random? reconnectRandom,
  }) : _reconnectBackoff = ReconnectBackoff(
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

  JSObject? _ws;
  Timer? _reconnectTimer;
  Timer? _heartbeatTimer;

  static const int maxRemoteAutoReconnectAttempts = 10;

  ConnectionPhase _phase = ConnectionPhase.disconnected;
  String? _lastBootId;
  int _lastSeq = 0;
  int _pendingReplayRemaining = 0;
  int _pendingReplayTargetSeq = 0;
  int _connEpoch = 0;
  int _lastInboundAtMs = 0;
  int _missedHeartbeats = 0;
  int _lastAckedSeq = 0;
  Timer? _pongTimeoutTimer;
  Completer<bool>? _livenessProbe;
  String? _livenessProbeId;
  bool _livenessProbeRequirePong = false;
  bool _disposed = false;
  bool _manualDisconnect = false;
  bool _reconnectPaused = false;
  Completer<WelcomeInfo>? _pendingWelcome;

  VanillaDshMuxEngine? _vanillaMux;
  StreamSubscription<StreamFrame>? _muxFramesSub;
  StreamSubscription<ConnectionPhase>? _muxPhasesSub;
  StreamSubscription<WelcomeInfo>? _muxWelcomesSub;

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

  WelcomeInfo? _lastWelcome;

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
    _lastInboundAtMs = 0;
    _missedHeartbeats = 0;
    final probe = _livenessProbe;
    _livenessProbe = null;
    _livenessProbeId = null;
    _livenessProbeRequirePong = false;
    if (probe != null && !probe.isCompleted) probe.complete(false);
    final old = _ws;
    _ws = null;
    if (old != null) {
      try {
        old.setProperty('onopen'.toJS, null);
        old.setProperty('onmessage'.toJS, null);
        old.setProperty('onerror'.toJS, null);
        old.setProperty('onclose'.toJS, null);
      } catch (_) {}
      try {
        old.callMethod<JSAny?>('close'.toJS);
      } catch (_) {}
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
    if (_transport.endpoint.isUnixSocket) {
      throw const GbridgeException(
        status: 503,
        code: 'gbridge/unix_socket_unsupported_on_web',
        message: 'Unix socket streaming is unavailable in browser mode.',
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
    welcomeCompleter.future.ignore();

    _activeConnects++;
    try {
      final token = _transport.endpoint.token;
      var cookieReady = false;
      if (token != null && token.isNotEmpty) {
        final exchanged = await _transport.exchangeAuthToken();
        if (_disposed || _manualDisconnect || epoch != _connEpoch) {
          throw const GbridgeException(
            status: 0,
            code: 'gbridge/ws_superseded',
            message: 'WebSocket connection superseded',
          );
        }
        // Only rely on cookie-only WS upgrade for exact same-origin hosts; cross-origin/SameSite/ITP
        // browsers may silently discard Set-Cookie even on 200 OK, so keep `?token=` attached there.
        final baseOrigin = _transport.endpoint.baseUri?.origin;
        final pageOrigin = (() {
          try {
            final loc = globalContext.getProperty<JSObject?>('location'.toJS);
            final orig = loc?.getProperty<JSAny?>('origin'.toJS);
            return (orig != null && orig.isA<JSString>()) ? (orig as JSString).toDart : null;
          } catch (_) {
            return null;
          }
        })();
        cookieReady = exchanged && baseOrigin != null && pageOrigin != null && baseOrigin == pageOrigin;
      }
      var wsUri = _transport.endpoint.resolveWsUri(wsPath);
      if (!cookieReady && token != null && token.isNotEmpty) {
        wsUri = wsUri.replace(queryParameters: {...wsUri.queryParameters, 'token': token});
      }

      _pendingWelcome = welcomeCompleter;
      final ctor = globalContext.getProperty<JSFunction>('WebSocket'.toJS);
      final ws = ctor.callAsConstructor<JSObject>(wsUri.toString().toJS);
      _ws = ws;

      ws.setProperty(
        'onopen'.toJS,
        ((JSAny? _) {
          if (epoch != _connEpoch) return;
          _lastInboundAtMs = DateTime.now().millisecondsSinceEpoch;
          _missedHeartbeats = 0;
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
        }).toJS,
      );

      ws.setProperty(
        'onmessage'.toJS,
        ((JSObject event) {
          if (epoch != _connEpoch) return;
          final data = event.getProperty<JSAny?>('data'.toJS);
          if (data != null && data.isA<JSString>()) {
            _onRawMessage((data as JSString).toDart);
          }
        }).toJS,
      );

      ws.setProperty(
        'onerror'.toJS,
        ((JSAny? _) {
          // Browsers fire `onerror` right BEFORE `onclose`; let `onclose` drive `_handleDisconnect`
          // so close codes `4001` / `1008` are never dropped by an earlier `_connEpoch++`!
          final rsAny = ws.getProperty<JSAny?>('readyState'.toJS);
          final readyState = (rsAny != null && rsAny.isA<JSNumber>()) ? (rsAny as JSNumber).toDartInt : 3;
          if (readyState != 2 && readyState != 3) {
            _handleDisconnect(epoch);
          }
        }).toJS,
      );

      ws.setProperty(
        'onclose'.toJS,
        ((JSObject? ev) {
          final codeAny = ev?.getProperty<JSAny?>('code'.toJS);
          final closeCode = (codeAny != null && codeAny.isA<JSNumber>())
              ? (codeAny as JSNumber).toDartInt
              : null;
          _handleDisconnect(epoch, closeCode: closeCode);
        }).toJS,
      );

      final info = await welcomeCompleter.future.timeout(const Duration(seconds: 12));
      if (epoch != _connEpoch) return info;
      _transport.clearPairCode();
      _reconnectBackoff.reset();
      _startHeartbeat(info.heartbeatMs);
      return info;
    } catch (err) {
      if (epoch == _connEpoch) {
        _connEpoch++;
        _pendingWelcome = null;
        _closeCurrentSocket();
        final isAuthRejected = err is GbridgeException &&
            (err.status == 401 || err.status == 403 || err.code == 'gbridge/unauthorized');
        if (isAuthRejected) {
          _pendingImmediateReconnect = false;
          _setPhase(ConnectionPhase.needsAuth);
        } else {
          final willReconnect =
              autoReconnect && !_manualDisconnect && !_disposed && !_reconnectPaused;
          if (willReconnect) {
            _setPhase(ConnectionPhase.reconnecting);
            if (!_pendingImmediateReconnect && _reconnectTimer == null) {
              _scheduleReconnect();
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
  bool _pendingImmediateReconnect = false;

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

  void reconnectNow() {
    if (_vanillaMux != null) {
      _vanillaMux!.reconnectNow();
      return;
    }
    if (_disposed || _manualDisconnect) return;
    _reconnectPaused = false;
    if (_activeConnects > 0) {
      _pendingImmediateReconnect = true;
      return;
    }
    _pendingImmediateReconnect = false;
    if (_phase == ConnectionPhase.connected && _ws != null) {
      unawaited(checkLiveness());
      return;
    }
    if (_reconnectTimer != null ||
        _phase == ConnectionPhase.reconnecting ||
        _phase == ConnectionPhase.disconnected ||
        _phase == ConnectionPhase.error) {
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

  Future<bool> checkLiveness({
    Duration timeout = const Duration(seconds: 3),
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
    final epoch = _connEpoch;
    // Coalesce concurrent probes; if this caller's shorter timeout expires while still on the
    // same epoch, clean up probe state and tear down the half-open dead connection!
    final existingProbe = _livenessProbe;
    if (existingProbe != null && !existingProbe.isCompleted) {
      final ok = await existingProbe.future.timeout(timeout, onTimeout: () => false);
      if (!ok && epoch == _connEpoch && !_disposed && !_manualDisconnect) {
        if (identical(_livenessProbe, existingProbe)) {
          _livenessProbe = null;
          _livenessProbeId = null;
          _livenessProbeRequirePong = false;
        }
        if (!existingProbe.isCompleted) {
          existingProbe.complete(false);
        }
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

  void _onRawMessage(String raw) {
    Map<String, dynamic> parsed;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      parsed = decoded;
    } catch (_) {
      return;
    }
    _lastInboundAtMs = DateTime.now().millisecondsSinceEpoch;
    _missedHeartbeats = 0;
    _pongTimeoutTimer?.cancel();
    _pongTimeoutTimer = null;
    final frame = StreamFrame.fromJson(parsed);
    final probe = _livenessProbe;
    if (probe != null && !probe.isCompleted) {
      final expectedId = _livenessProbeId;
      final isMatchingPong = frame.op == 'pong' &&
          (expectedId == null || parsed['id'] == null || parsed['id'].toString() == expectedId);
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
          if (_lastInboundAtMs > 0 && sinceLastInbound < pongTimeoutMs) {
            _missedHeartbeats = 0;
            return;
          }
          _missedHeartbeats++;
          // Require 2 consecutive missed heartbeats before tearing down the socket, arming a
          // crisp follow-up pong timer on retry so blackholed sockets drop promptly while
          // protecting live connections from browser background tab timer throttling/coalescing.
          if (_missedHeartbeats >= 2) {
            _handleDisconnect(epoch);
          } else {
            sendPing('retry-${DateTime.now().millisecondsSinceEpoch}');
            _pongTimeoutTimer?.cancel();
            _pongTimeoutTimer = Timer(Duration(milliseconds: retryTimeoutMs), () {
              if (epoch != _connEpoch || _phase != ConnectionPhase.connected) return;
              final sinceRetry = DateTime.now().millisecondsSinceEpoch - _lastInboundAtMs;
              if (_lastInboundAtMs == 0 || sinceRetry >= retryTimeoutMs) {
                _handleDisconnect(epoch);
              } else {
                _missedHeartbeats = 0;
              }
            });
          }
        });
      }
    });
  }

  void _handleDisconnect(int epoch, {int? closeCode}) {
    if (epoch != _connEpoch) return;
    _connEpoch++;
    _closeCurrentSocket();
    final isRevoked = closeCode == 4001 || closeCode == 1008;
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
      // If WS closed before welcome (browser hides HTTP 401/403 status), probe HTTP capabilities once
      // so invalid/expired credentials stop reconnecting and surface `needsAuth`.
      if (pending != null) {
        _setPhase(ConnectionPhase.reconnecting);
        final probeEpoch = _connEpoch;
        unawaited(_probeAuthAfterPreWelcomeClose(probeEpoch));
        return;
      }
      _setPhase(ConnectionPhase.reconnecting);
      if (_reconnectTimer == null) _scheduleReconnect();
    } else {
      _setPhase(ConnectionPhase.disconnected);
    }
  }

  Future<void> _probeAuthAfterPreWelcomeClose(int probeEpoch) async {
    try {
      await _transport.requestJson(
        'GET',
        '/gbridge/v1/capabilities',
        retryAuth: false,
        reloadRetryAttempt: 4,
        timeoutOverride: const Duration(seconds: 4),
      );
    } on GbridgeException catch (e) {
      if (probeEpoch != _connEpoch) return;
      if (e.status == 401 || e.status == 403) {
        if (!_disposed && !_manualDisconnect) {
          _pendingImmediateReconnect = false;
          _setPhase(ConnectionPhase.needsAuth);
        }
        return;
      }
    } catch (_) {}
    if (probeEpoch != _connEpoch) return;
    if (!_disposed && !_manualDisconnect && !_reconnectPaused && autoReconnect) {
      _setPhase(ConnectionPhase.reconnecting);
      if (_reconnectTimer == null) _scheduleReconnect();
    }
  }

  void _scheduleReconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (_reconnectPaused) {
      _setPhase(ConnectionPhase.disconnected);
      return;
    }
    final delay = _reconnectBackoff.nextDelay();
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
    try {
      ws.callMethod<JSAny?>('send'.toJS, jsonEncode(payload).toJS);
    } catch (_) {}
  }

  void _setPhase(ConnectionPhase next) {
    if (_phase == next) return;
    _phase = next;
    if (!_phaseController.isClosed) _phaseController.add(next);
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    _reconnectPaused = false;
    _pendingImmediateReconnect = false;
    _lastInboundAtMs = 0;
    _missedHeartbeats = 0;
    _connEpoch++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _pongTimeoutTimer?.cancel();
    _pongTimeoutTimer = null;
    final probe = _livenessProbe;
    _livenessProbe = null;
    _livenessProbeId = null;
    _livenessProbeRequirePong = false;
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
    final oldWs = _ws;
    _ws = null;
    if (oldWs != null) {
      try {
        oldWs.setProperty('onopen'.toJS, null);
        oldWs.setProperty('onmessage'.toJS, null);
        oldWs.setProperty('onerror'.toJS, null);
        oldWs.setProperty('onclose'.toJS, null);
      } catch (_) {}
      try {
        oldWs.callMethod<JSAny?>('close'.toJS, 1000.toJS, 'client disconnect'.toJS);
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
