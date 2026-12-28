import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'crypto_utils.dart';
import 'models.dart';
import 'transport_common.dart';

/// Creates the platform-specific [HermesHttpTransport] (IO implementation).
HermesHttpTransport createHermesHttpTransport(
  HermesEndpoint endpoint, {
  Duration timeout = const Duration(seconds: 25),
  HermesEtagCache? etagCache,
}) {
  return HermesIoHttpTransport(
    endpoint,
    timeout: timeout,
    etagCache: etagCache,
  );
}

/// `dart:io` HTTP transport with:
/// - Strict per-host `host:port` TLS self-signed / TOFU SHA-256 fingerprint verification;
/// - RFC 9110 ETag / `If-None-Match` -> `304 Not Modified` conditional caching;
/// - Zero spoofed `Origin` / `Sec-Fetch-Site` headers;
/// - `X-Hermes-Background: 1` silent polling header;
/// - 401 Singleflight Refresh retry-once without ever wiping credentials on timeout/5xx.
class HermesIoHttpTransport extends HermesHttpTransport {
  HermesIoHttpTransport(
    this.endpoint, {
    this.timeout = const Duration(seconds: 25),
    HermesEtagCache? etagCache,
  }) : etagCache = etagCache ?? HermesEtagCache() {
    _client = _createClient();
  }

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

  late HttpClient _client;
  bool _closed = false;

  /// Exposes the configured [HttpClient] (with per-host TLS pinning) for WebSocket upgrades.
  HttpClient get rawHttpClient => _client;

  HttpClient _createClient() {
    final client = HttpClient();
    client.idleTimeout = const Duration(seconds: 15);
    client.connectionTimeout = const Duration(seconds: 12);
    client.maxConnectionsPerHost = 8;

    final policy = endpoint.tlsPolicy;
    final targetHost = endpoint.baseUri.host.toLowerCase();
    final targetPort = endpoint.effectivePort;
    final pinnedNormalized = policy.pinnedSha256Fingerprint == null
        ? null
        : normalizeSha256Fingerprint(policy.pinnedSha256Fingerprint!);

    if (policy.allowSelfSigned ||
        (pinnedNormalized != null && pinnedNormalized.isNotEmpty) ||
        policy.onCertificateObserved != null) {
      client.badCertificateCallback = (X509Certificate cert, String host, int port) {
        final fingerprint = sha256Hex(cert.der);
        policy.onCertificateObserved?.call(host, port, fingerprint);
        // Never allow certificates for unrelated hosts/ports!
        if (host.toLowerCase() != targetHost || port != targetPort) {
          return false;
        }
        if (pinnedNormalized != null && pinnedNormalized.isNotEmpty) {
          return constantTimeEquals(pinnedNormalized, fingerprint);
        }
        return policy.allowSelfSigned;
      };
    }
    return client;
  }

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
      final deadline = DateTime.now().add(effectiveTimeout);
      Duration remainingBudget() {
        final left = deadline.difference(DateTime.now());
        if (left <= Duration.zero) {
          throw TimeoutException('Total request deadline exceeded', effectiveTimeout);
        }
        return left;
      }

      HttpClientRequest? req;
      try {
        req = await _client.openUrl(method.toUpperCase(), uri).timeout(remainingBudget());
        req.followRedirects = followRedirects;

        if (includeAuth) {
          for (final entry in buildAuthHeaders().entries) {
            req.headers.set(entry.key, entry.value);
          }
        }
        if (background) {
          req.headers.set('X-Hermes-Background', '1');
        }
        if (cached != null) {
          req.headers.set(HttpHeaders.ifNoneMatchHeader, cached.etag);
        }
        if (contentType != null && contentType.isNotEmpty) {
          req.headers.set(HttpHeaders.contentTypeHeader, contentType);
        }
        if (headers != null) {
          for (final entry in headers.entries) {
            req.headers.set(entry.key, entry.value);
          }
        }
        if (bodyBytes != null && bodyBytes.isNotEmpty) {
          req.contentLength = bodyBytes.length;
          req.add(bodyBytes);
        }

        final res = await req.close().timeout(remainingBudget());
        final resHeaders = <String, List<String>>{};
        res.headers.forEach((name, values) {
          resHeaders[name.toLowerCase()] = List<String>.unmodifiable(values);
        });

        final chunks = BytesBuilder(copy: false);
        await () async {
          await for (final chunk in res) {
            chunks.add(chunk);
          }
        }()
            .timeout(remainingBudget());
        final resBytes = chunks.takeBytes();

        if (res.statusCode == HttpStatus.notModified && cached != null) {
          return HermesRawHttpResponse(
            statusCode: HttpStatus.ok,
            headers: cached.headers,
            bytes: cached.bytes,
            fromEtagCache: true,
          );
        }

        if (useEtagCache &&
            method.toUpperCase() == 'GET' &&
            res.statusCode == HttpStatus.ok) {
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
          statusCode: res.statusCode,
          headers: Map<String, List<String>>.unmodifiable(resHeaders),
          bytes: resBytes,
        );
      } on TimeoutException catch (e) {
        try {
          req?.abort();
        } catch (_) {}
        throw HermesException(
          status: 0,
          code: 'hermes/timeout',
          message: 'Request timed out: ${e.message ?? uri.path}',
          details: e,
        );
      } on HandshakeException catch (e) {
        throw HermesException(
          status: 0,
          code: 'hermes/tls_error',
          message: 'TLS handshake failed: ${e.message}',
          details: e,
        );
      } on SocketException catch (e) {
        throw HermesException(
          status: 0,
          code: 'hermes/network_error',
          message: 'Network error: ${e.message}',
          details: e,
        );
      } on HttpException catch (e) {
        throw HermesException(
          status: 0,
          code: 'hermes/http_io_error',
          message: 'HTTP error: ${e.message}',
          details: e,
        );
      }
    }

    final first = await executeOnce();
    if (first.statusCode == HttpStatus.unauthorized &&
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
    if (_closed) {
      throw const HermesException(
        status: 0,
        code: 'hermes/transport_closed',
        message: 'HTTP transport is already closed',
      );
    }
    final uri = endpoint.resolveHttpUri(path, query);
    final req = await _client.openUrl('GET', uri).timeout(timeout);
    if (includeAuth) {
      for (final entry in buildAuthHeaders().entries) {
        req.headers.set(entry.key, entry.value);
      }
    }
    if (background) {
      req.headers.set('X-Hermes-Background', '1');
    }
    if (rangeStart != null) {
      req.headers.set(
        HttpHeaders.rangeHeader,
        rangeEnd != null ? 'bytes=$rangeStart-$rangeEnd' : 'bytes=$rangeStart-',
      );
    }
    final res = await req.close().timeout(timeout);
    if (res.statusCode != HttpStatus.ok &&
        res.statusCode != HttpStatus.partialContent) {
      final body = await res.fold<BytesBuilder>(
        BytesBuilder(copy: false),
        (b, chunk) => b..add(chunk),
      );
      final resHeaders = <String, List<String>>{};
      res.headers.forEach((k, v) {
        resHeaders[k.toLowerCase()] = List<String>.unmodifiable(v);
      });
      throw buildHttpException(HermesRawHttpResponse(
        statusCode: res.statusCode,
        headers: resHeaders,
        bytes: body.takeBytes(),
      ));
    }
    yield* res;
  }

  @override
  void resetConnectionPool() {
    if (_closed) return;
    final old = _client;
    _client = _createClient();
    try {
      old.close(force: true);
    } catch (_) {}
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    try {
      _client.close(force: true);
    } catch (_) {}
  }
}
