import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'models.dart';

/// Raw HTTP response returned by platform transport adapters.
@immutable
class HermesRawHttpResponse {
  const HermesRawHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.bytes,
    this.fromEtagCache = false,
  });

  final int statusCode;

  /// Lowercase header name -> list of values (preserves multiple `set-cookie` headers).
  final Map<String, List<String>> headers;
  final Uint8List bytes;
  final bool fromEtagCache;

  String? headerValue(String name) {
    final values = headers[name.toLowerCase()];
    if (values == null || values.isEmpty) return null;
    return values.first;
  }

  List<String> headerValues(String name) =>
      headers[name.toLowerCase()] ?? const <String>[];

  String? get etag => headerValue('etag');
  String? get location => headerValue('location');
  String? get contentType => headerValue('content-type');
  int? get retryAfterSeconds => asIntOrNull(headerValue('retry-after'));

  String decodeText() => utf8.decode(bytes, allowMalformed: true);

  Object? decodeJson() {
    if (bytes.isEmpty) return const <String, dynamic>{};
    return jsonDecode(decodeText());
  }
}

/// Multipart file part for streaming upload (`POST /api/chat/file-upload`,
/// `POST /api/files/upload-stream`).
@immutable
class HermesMultipartFile {
  const HermesMultipartFile({
    required this.fieldName,
    required this.filename,
    required this.bytes,
    this.contentType = 'application/octet-stream',
  });

  final String fieldName;
  final String filename;
  final Uint8List bytes;
  final String contentType;
}

/// Extracts `name=value` cookie pairs from raw `Set-Cookie` header values and
/// merges them into a single HTTP `Cookie` request header string.
String mergeSetCookieHeaders(
  String? existingCookieHeader,
  Iterable<String> setCookieHeaders,
) {
  final pairs = <String, String>{};
  if (existingCookieHeader != null && existingCookieHeader.trim().isNotEmpty) {
    for (final part in existingCookieHeader.split(';')) {
      final idx = part.indexOf('=');
      if (idx > 0) {
        final name = part.substring(0, idx).trim();
        final value = part.substring(idx + 1).trim();
        if (name.isNotEmpty) pairs[name] = value;
      }
    }
  }
  for (final raw in setCookieHeaders) {
    final firstSegment = raw.split(';').first;
    final idx = firstSegment.indexOf('=');
    if (idx <= 0) continue;
    final name = firstSegment.substring(0, idx).trim();
    final value = firstSegment.substring(idx + 1).trim();
    if (name.isEmpty) continue;
    if (value.isEmpty) {
      pairs.remove(name);
    } else {
      pairs[name] = value;
    }
  }
  return pairs.entries.map((e) => '${e.key}=${e.value}').join('; ');
}

/// Encodes a multipart/form-data payload using a unique boundary.
({Uint8List body, String contentType}) encodeMultipartFormData({
  Map<String, String> fields = const <String, String>{},
  List<HermesMultipartFile> files = const <HermesMultipartFile>[],
  String? boundary,
}) {
  final b = boundary ??
      '----HermesDartBoundary${DateTime.now().microsecondsSinceEpoch}';
  final builder = BytesBuilder(copy: false);

  for (final entry in fields.entries) {
    builder.add(utf8.encode('--$b\r\n'));
    builder.add(utf8.encode(
      'Content-Disposition: form-data; name="${_escapeMultipartParam(entry.key)}"\r\n\r\n',
    ));
    builder.add(utf8.encode('${entry.value}\r\n'));
  }

  for (final file in files) {
    builder.add(utf8.encode('--$b\r\n'));
    builder.add(utf8.encode(
      'Content-Disposition: form-data; name="${_escapeMultipartParam(file.fieldName)}"; '
      'filename="${_escapeMultipartParam(file.filename)}"\r\n',
    ));
    builder.add(utf8.encode('Content-Type: ${file.contentType}\r\n\r\n'));
    builder.add(file.bytes);
    builder.add(utf8.encode('\r\n'));
  }

  builder.add(utf8.encode('--$b--\r\n'));
  return (
    body: builder.takeBytes(),
    contentType: 'multipart/form-data; boundary=$b',
  );
}

String _escapeMultipartParam(String raw) =>
    raw.replaceAll('\r', '').replaceAll('\n', '').replaceAll('"', '%22');

/// LRU-bounded ETag conditional cache (`GET` URL -> `{etag, bytes, headers}`).
class HermesEtagCache {
  HermesEtagCache({this.maxEntries = 128});

  final int maxEntries;
  final Map<String, ({String etag, Uint8List bytes, Map<String, List<String>> headers})>
      _entries = {};

  ({String etag, Uint8List bytes, Map<String, List<String>> headers})? get(
    String cacheKey,
  ) {
    final hit = _entries.remove(cacheKey);
    if (hit == null) return null;
    _entries[cacheKey] = hit;
    return hit;
  }

  void put(
    String cacheKey, {
    required String etag,
    required Uint8List bytes,
    required Map<String, List<String>> headers,
  }) {
    if (etag.trim().isEmpty) return;
    _entries.remove(cacheKey);
    _entries[cacheKey] = (etag: etag.trim(), bytes: bytes, headers: headers);
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  void invalidate(String cacheKey) => _entries.remove(cacheKey);

  void clear() => _entries.clear();
}

/// Converts a non-2xx [HermesRawHttpResponse] into a structured [HermesException].
HermesException buildHttpException(HermesRawHttpResponse res) {
  final status = res.statusCode;
  String message = 'HTTP $status';
  String code = switch (status) {
    401 => 'hermes/unauthorized',
    403 => 'hermes/forbidden',
    404 => 'hermes/not_found',
    409 => 'hermes/conflict',
    429 => 'hermes/rate_limited',
    >= 500 && < 600 => 'hermes/server_error',
    _ => 'hermes/http_$status',
  };
  Object? details;
  try {
    final decoded = res.decodeJson();
    if (decoded is Map) {
      final map = asJsonMap(decoded);
      details = map;
      final detail = map['detail'] ?? map['error'] ?? map['message'];
      if (detail is String && detail.trim().isNotEmpty) {
        message = detail.trim();
      } else if (detail is Map) {
        final nested = asJsonMap(detail);
        final nestedMsg = nested['message'] ?? nested['detail'];
        if (nestedMsg is String && nestedMsg.trim().isNotEmpty) {
          message = nestedMsg.trim();
        }
        final nestedCode = asNonEmptyString(nested['code']);
        if (nestedCode != null) code = nestedCode;
      }
      final topCode = asNonEmptyString(map['code']);
      if (topCode != null) code = topCode;
    }
  } catch (_) {
    final text = res.decodeText().trim();
    if (text.isNotEmpty) {
      message = text.length > 240 ? '${text.substring(0, 240)}…' : text;
    }
  }
  return HermesException(
    status: status,
    code: code,
    message: message,
    retryAfterSeconds: res.retryAfterSeconds,
    details: details,
  );
}

/// Cross-platform HTTP transport contract implemented by IO (`dart:io`) and Web (`dart:js_interop`).
abstract class HermesHttpTransport {
  HermesEndpoint get endpoint;
  Duration get timeout;
  HermesEtagCache get etagCache;

  /// Callback returning current auth credentials (Bearer token / session cookie).
  HermesTokenBundle Function()? get credentialsProvider;
  set credentialsProvider(HermesTokenBundle Function()? provider);

  /// Singleflight 401 refresh callback: returns `true` if a fresh access token was minted.
  Future<bool> Function()? get onUnauthorizedRefresh;
  set onUnauthorizedRefresh(Future<bool> Function()? callback);

  /// Sends a raw HTTP request against [endpoint] (or an absolute [overrideUri]).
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
  });

  /// Sends a JSON request and decodes the response as a JSON Map.
  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Uri? overrideUri,
    Map<String, String>? query,
    Map<String, String>? headers,
    Object? body,
    bool useEtagCache = false,
    bool background = false,
    bool includeAuth = true,
    bool allowAuthRetry = true,
    Duration? timeoutOverride,
  }) async {
    final res = await sendRaw(
      method: method,
      path: path,
      overrideUri: overrideUri,
      query: query,
      headers: headers,
      bodyBytes: body == null ? null : Uint8List.fromList(utf8.encode(jsonEncode(body))),
      contentType: body == null ? null : 'application/json',
      useEtagCache: useEtagCache,
      background: background,
      includeAuth: includeAuth,
      allowAuthRetry: allowAuthRetry,
      timeoutOverride: timeoutOverride,
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw buildHttpException(res);
    }
    final decoded = res.decodeJson();
    if (decoded is Map) return asJsonMap(decoded);
    return <String, dynamic>{'data': decoded};
  }

  /// Sends a conditional `GET` request with ETag caching and returns cache metadata.
  Future<HermesCachedResponse<Map<String, dynamic>>> requestCachedJson(
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
    bool background = false,
    bool includeAuth = true,
    Duration? timeoutOverride,
  }) async {
    final res = await sendRaw(
      method: 'GET',
      path: path,
      query: query,
      headers: headers,
      useEtagCache: true,
      background: background,
      includeAuth: includeAuth,
      timeoutOverride: timeoutOverride,
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw buildHttpException(res);
    }
    final decoded = res.decodeJson();
    final map = decoded is Map ? asJsonMap(decoded) : <String, dynamic>{'data': decoded};
    return HermesCachedResponse<Map<String, dynamic>>(
      data: map,
      etag: res.etag,
      fromCache: res.fromEtagCache,
    );
  }

  /// Uploads multipart files and fields (`POST /api/chat/file-upload`, `/api/files/upload-stream`).
  Future<Map<String, dynamic>> uploadMultipart(
    String path, {
    Map<String, String>? query,
    Map<String, String> fields = const <String, String>{},
    List<HermesMultipartFile> files = const <HermesMultipartFile>[],
    bool background = false,
    Duration? timeoutOverride,
  }) async {
    final encoded = encodeMultipartFormData(fields: fields, files: files);
    final res = await sendRaw(
      method: 'POST',
      path: path,
      query: query,
      bodyBytes: encoded.body,
      contentType: encoded.contentType,
      background: background,
      timeoutOverride: timeoutOverride ?? const Duration(seconds: 60),
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw buildHttpException(res);
    }
    final decoded = res.decodeJson();
    return decoded is Map ? asJsonMap(decoded) : <String, dynamic>{'data': decoded};
  }

  /// Downloads binary bytes with optional HTTP `Range` support (e.g. `bytes=0-65535`).
  Future<HermesRawHttpResponse> downloadBytes(
    String path, {
    Map<String, String>? query,
    int? rangeStart,
    int? rangeEnd,
    bool background = false,
    bool includeAuth = true,
    Duration? timeoutOverride,
  }) async {
    final headers = <String, String>{};
    if (rangeStart != null) {
      headers['Range'] =
          rangeEnd != null ? 'bytes=$rangeStart-$rangeEnd' : 'bytes=$rangeStart-';
    }
    final res = await sendRaw(
      method: 'GET',
      path: path,
      query: query,
      headers: headers.isEmpty ? null : headers,
      background: background,
      includeAuth: includeAuth,
      timeoutOverride: timeoutOverride,
    );
    if (res.statusCode != 200 && res.statusCode != 206) {
      throw buildHttpException(res);
    }
    return res;
  }

  /// Streams response bytes directly (for large media/backup/export downloads).
  Stream<List<int>> openByteStream(
    String path, {
    Map<String, String>? query,
    int? rangeStart,
    int? rangeEnd,
    bool background = false,
    bool includeAuth = true,
  });

  /// Builds auth headers for the current credentials without spoofing `Origin`/`Sec-Fetch-Site`.
  Map<String, String> buildAuthHeaders() {
    final creds = credentialsProvider?.call();
    if (creds == null) return const <String, String>{};
    final out = <String, String>{};
    if (creds.hasBearer) {
      if (creds.useSessionTokenHeader) {
        out['X-Hermes-Session-Token'] = creds.accessToken!;
      } else {
        out['Authorization'] = 'Bearer ${creds.accessToken!}';
      }
    }
    if (creds.hasCookie) {
      out['Cookie'] = creds.cookieHeader!;
    }
    return out;
  }

  /// Resets pooled sockets (e.g. after Wi-Fi <-> cellular transitions).
  void resetConnectionPool();

  /// Releases underlying HTTP resources.
  void close();
}
