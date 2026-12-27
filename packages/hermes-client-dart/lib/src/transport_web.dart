import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'models.dart';
import 'transport_common.dart';

/// Creates the platform-specific [HermesHttpTransport] (Web `fetch` implementation).
HermesHttpTransport createHermesHttpTransport(
  HermesEndpoint endpoint, {
  Duration timeout = const Duration(seconds: 25),
  HermesEtagCache? etagCache,
}) {
  return HermesWebHttpTransport(
    endpoint,
    timeout: timeout,
    etagCache: etagCache,
  );
}

/// Browser `fetch`-based HTTP transport for Flutter Web (`dart:js_interop`).
class HermesWebHttpTransport extends HermesHttpTransport {
  HermesWebHttpTransport(
    this.endpoint, {
    this.timeout = const Duration(seconds: 25),
    HermesEtagCache? etagCache,
  }) : etagCache = etagCache ?? HermesEtagCache();

  @override
  final HermesEndpoint endpoint;

  @override
  final Duration timeout;

  @override
  final HermesEtagCache etagCache;

  @override
  HermesTokenBundle Function()? credentialsProvider;

  @override
  Future<bool> Function()? onUnauthorizedRefresh;

  bool _closed = false;

  @override
  Future<HermesRawHttpResponse> sendRaw({
    required String method,
    required String path,
    Uri? overrideUri,
    Map<String, String>? query,
    Map<String, String>? headers,
    Uint8List? bodyBytes,
    String? contentType,
    bool followRedirects = true,
    bool useEtagCache = false,
    bool background = false,
    bool includeAuth = true,
    bool allowAuthRetry = true,
    Duration? timeoutOverride,
  }) async {
    if (_closed) {
      throw const HermesException(
        status: 0,
        code: 'hermes/transport_closed',
        message: 'HTTP transport is already closed',
      );
    }

    final uri = overrideUri ?? endpoint.resolveHttpUri(path, query);
    final effectiveTimeout = timeoutOverride ?? timeout;

    Future<HermesRawHttpResponse> executeOnce() async {
      final cacheKey = uri.toString();
      final cached =
          (useEtagCache && method.toUpperCase() == 'GET') ? etagCache.get(cacheKey) : null;

      final init = JSObject();
      init.setProperty('method'.toJS, method.toUpperCase().toJS);
      init.setProperty('redirect'.toJS, (followRedirects ? 'follow' : 'manual').toJS);

      final jsHeaders = JSObject();
      if (includeAuth) {
        for (final entry in buildAuthHeaders().entries) {
          // Browsers forbid setting the Cookie header manually via fetch.
          if (entry.key.toLowerCase() == 'cookie') continue;
          jsHeaders.setProperty(entry.key.toJS, entry.value.toJS);
        }
      }
      if (background) {
        jsHeaders.setProperty('X-Hermes-Background'.toJS, '1'.toJS);
      }
      if (cached != null) {
        jsHeaders.setProperty('If-None-Match'.toJS, cached.etag.toJS);
      }
      if (contentType != null && contentType.isNotEmpty) {
        jsHeaders.setProperty('Content-Type'.toJS, contentType.toJS);
      }
      if (headers != null) {
        for (final entry in headers.entries) {
          if (entry.key.toLowerCase() == 'cookie') continue;
          jsHeaders.setProperty(entry.key.toJS, entry.value.toJS);
        }
      }
      init.setProperty('headers'.toJS, jsHeaders);

      if (bodyBytes != null && bodyBytes.isNotEmpty) {
        init.setProperty('body'.toJS, bodyBytes.toJS);
      }

      final abortCtor = globalContext.getProperty<JSFunction?>('AbortController'.toJS);
      final abortCtrl = abortCtor?.callAsConstructor<JSObject>();
      if (abortCtrl != null) {
        final signal = abortCtrl.getProperty<JSAny?>('signal'.toJS);
        if (signal != null) {
          init.setProperty('signal'.toJS, signal);
        }
      }

      try {
        final promise = globalContext.callMethod<JSPromise<JSObject>>(
          'fetch'.toJS,
          uri.toString().toJS,
          init,
        );
        final response = await promise.toDart.timeout(effectiveTimeout);
        final status =
            (response.getProperty<JSNumber>('status'.toJS)).toDartInt;

        final resHeaders = <String, List<String>>{};
        final headersObj = response.getProperty<JSObject?>('headers'.toJS);
        if (headersObj != null) {
          headersObj.callMethod<JSAny?>(
            'forEach'.toJS,
            ((JSString value, JSString key) {
              final k = key.toDart.toLowerCase();
              resHeaders.putIfAbsent(k, () => <String>[]).add(value.toDart);
            }).toJS,
          );
        }

        final bufPromise =
            response.callMethod<JSPromise<JSArrayBuffer>>('arrayBuffer'.toJS);
        final arrayBuf = await bufPromise.toDart.timeout(effectiveTimeout);
        final resBytes = arrayBuf.toDart.asUint8List();

        if (status == 304 && cached != null) {
          return HermesRawHttpResponse(
            statusCode: 200,
            headers: cached.headers,
            bytes: cached.bytes,
            fromEtagCache: true,
          );
        }

        if (useEtagCache && method.toUpperCase() == 'GET' && status == 200) {
          final etag = resHeaders['etag']?.firstOrNull;
          if (etag != null && etag.trim().isNotEmpty) {
            etagCache.put(
              cacheKey,
              etag: etag,
              bytes: resBytes,
              headers: resHeaders,
            );
          }
        }

        return HermesRawHttpResponse(
          statusCode: status,
          headers: Map<String, List<String>>.unmodifiable(resHeaders),
          bytes: resBytes,
        );
      } on TimeoutException catch (e) {
        try {
          abortCtrl?.callMethod<JSAny?>('abort'.toJS);
        } catch (_) {}
        throw HermesException(
          status: 0,
          code: 'hermes/timeout',
          message: 'Fetch request timed out: ${e.message ?? uri.path}',
          details: e,
        );
      } catch (e) {
        if (e is HermesException) rethrow;
        throw HermesException(
          status: 0,
          code: 'hermes/network_error',
          message: 'Fetch error: $e',
          details: e,
        );
      }
    }

    final first = await executeOnce();
    if (first.statusCode == 401 &&
        includeAuth &&
        allowAuthRetry &&
        onUnauthorizedRefresh != null) {
      final refreshed = await onUnauthorizedRefresh!();
      if (refreshed) {
        return executeOnce();
      }
    }
    return first;
  }

  @override
  Stream<List<int>> openByteStream(
    String path, {
    Map<String, String>? query,
    int? rangeStart,
    int? rangeEnd,
    bool background = false,
    bool includeAuth = true,
  }) async* {
    final res = await downloadBytes(
      path,
      query: query,
      rangeStart: rangeStart,
      rangeEnd: rangeEnd,
      background: background,
      includeAuth: includeAuth,
    );
    yield res.bytes;
  }

  @override
  void resetConnectionPool() {}

  @override
  void close() {
    _closed = true;
  }
}
