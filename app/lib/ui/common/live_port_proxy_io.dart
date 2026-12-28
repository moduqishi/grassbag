import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:gbridge_client/gbridge_client.dart';

abstract class LivePortLoopbackProxy {
  String get rootUrl;
  int get targetPort;
  Future<void> dispose();
}

class _IoLivePortLoopbackProxy implements LivePortLoopbackProxy {
  _IoLivePortLoopbackProxy({
    required this.server,
    required this.secretToken,
    required this.targetPort,
  });

  final HttpServer server;
  final String secretToken;

  @override
  final int targetPort;

  @override
  String get rootUrl => 'http://127.0.0.1:${server.port}/__gb_auth_$secretToken';

  @override
  Future<void> dispose() async {
    try {
      await server.close(force: true);
    } catch (_) {}
  }
}

const int livePortProxyMaxRequestBodyBytes = 16 * 1024 * 1024;

final RegExp _controlCharsPattern = RegExp(r'[\x00-\x1F\x7F]');

String _decodePercentAscii(String input) {
  return input.replaceAllMapped(RegExp(r'%([0-9A-Fa-f]{2})'), (m) {
    final code = int.tryParse(m.group(1)!, radix: 16);
    if (code == null) return m.group(0)!;
    return String.fromCharCode(code);
  });
}

/// Normalizes a post-bootstrap redirect target into a safe same-origin path with a
/// single leading `/`, preventing protocol-relative (`//`, `/\`) open redirects and
/// header/URL control-character injection.
String sanitizeLoopbackRedirectTarget(String rawRest, {String? rawQuery}) {
  final decodedRest = _decodePercentAscii(rawRest);
  if (rawRest.isEmpty ||
      !rawRest.startsWith('/') ||
      rawRest.startsWith('//') ||
      decodedRest.startsWith('//') ||
      rawRest.contains(r'\') ||
      decodedRest.contains(r'\') ||
      _controlCharsPattern.hasMatch(rawRest) ||
      _controlCharsPattern.hasMatch(decodedRest)) {
    return '/';
  }
  final decodedQuery = rawQuery != null ? _decodePercentAscii(rawQuery) : null;
  final safeQuery = rawQuery != null &&
          rawQuery.isNotEmpty &&
          !_controlCharsPattern.hasMatch(rawQuery) &&
          !_controlCharsPattern.hasMatch(decodedQuery!)
      ? rawQuery
      : null;
  final candidate = safeQuery != null ? '$rawRest?$safeQuery' : rawRest;
  final parsed = Uri.tryParse(candidate);
  if (parsed == null || parsed.hasScheme || parsed.hasAuthority) {
    return '/';
  }
  return candidate;
}

bool _isLoopbackHost(String host) {
  final lower = host.toLowerCase();
  return lower == '127.0.0.1' ||
      lower == 'localhost' ||
      lower == '::1' ||
      lower == '0.0.0.0';
}

/// Sanitizes an upstream HTTP `Location` header before forwarding it from the local
/// loopback reverse proxy to the preview WebView.
///
/// - Rejects headers containing CR/LF or any ASCII control characters (raw or percent-encoded).
/// - Rejects protocol-relative (`//`, `/\`) and backslash-smuggled targets.
/// - Blocks dangerous/untrusted schemes (`javascript:`, `file:`, `data:`, `intent:`, `blob:`, etc.)
///   as well as external origins outside the proxied loopback host.
/// - Rewrites absolute loopback URLs targeting the proxied service to
///   `http://127.0.0.1:<proxyPort>/...`, preserving safe path/query/fragment.
/// - Preserves safe relative redirect targets (e.g. `/app/index.html`, `./login`).
String? sanitizeLivePortProxyLocation(
  String? rawLocation, {
  required int proxyPort,
  int? targetPort,
}) {
  if (rawLocation == null || proxyPort <= 0 || proxyPort > 65535) {
    return null;
  }
  if (_controlCharsPattern.hasMatch(rawLocation)) {
    return null;
  }
  final trimmed = rawLocation.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  final decoded = _decodePercentAscii(trimmed);
  if (_controlCharsPattern.hasMatch(decoded)) {
    return null;
  }
  if (trimmed.startsWith('//') ||
      decoded.startsWith('//') ||
      trimmed.contains(r'\') ||
      decoded.contains(r'\')) {
    return null;
  }

  final uri = Uri.tryParse(trimmed);
  if (uri == null) {
    return null;
  }

  if (uri.hasScheme) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return null;
    }
    if (!uri.hasAuthority || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
      return null;
    }
    if (!_isLoopbackHost(uri.host)) {
      return null;
    }
    if (targetPort != null && uri.port != targetPort && uri.port != proxyPort) {
      return null;
    }
    final decodedPath = _decodePercentAscii(uri.path);
    if (uri.path.startsWith('//') ||
        decodedPath.startsWith('//') ||
        uri.path.contains(r'\') ||
        decodedPath.contains(r'\')) {
      return null;
    }
    final rewritten = uri.replace(
      scheme: 'http',
      userInfo: '',
      host: '127.0.0.1',
      port: proxyPort,
      path: uri.path.isEmpty ? '/' : null,
    );
    return rewritten.toString();
  }

  if (uri.hasAuthority) {
    return null;
  }
  return trimmed;
}

Future<void> _rejectPayloadTooLarge(HttpRequest req) async {
  req.response.statusCode = HttpStatus.requestEntityTooLarge;
  req.response.persistentConnection = false;
  req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
  req.response.headers.set(HttpHeaders.connectionHeader, 'close');
  req.response.contentLength = 0;
  try {
    final socket = await req.response.detachSocket(writeHeaders: true);
    await socket.flush();
    // Graceful half-close (RFC 7230 §6.6): drain any already-in-flight request bytes
    // briefly while closing the write side so the peer reliably reads 413 instead of TCP RST.
    var cleaned = false;
    late final StreamSubscription<Uint8List> sub;
    Timer? guard;
    void cleanup() {
      if (cleaned) return;
      cleaned = true;
      guard?.cancel();
      unawaited(sub.cancel());
      socket.destroy();
    }

    sub = socket.listen(
      (_) {},
      onError: (_) => cleanup(),
      onDone: cleanup,
      cancelOnError: true,
    );
    guard = Timer(const Duration(seconds: 2), cleanup);
    await socket.close();
  } catch (_) {
    try {
      await req.response.close();
    } catch (_) {}
  }
}

bool _hasValidLoopbackCookie(HttpRequest req, String secretToken) {
  for (final c in req.cookies) {
    if (c.name == '__gb_lp' && c.value == secretToken) return true;
  }
  final rawCookie = req.headers.value(HttpHeaders.cookieHeader) ?? '';
  if (rawCookie.isEmpty) return false;
  for (final part in rawCookie.split(';')) {
    final trimmed = part.trim();
    if (trimmed == '__gb_lp=$secretToken') return true;
  }
  return false;
}

/// Starts an ephemeral `127.0.0.1:0` loopback HTTP adapter inside the Flutter process that
/// transparently tunnels WebView requests (HTML, ES modules, CSS, images, API calls) over
/// `AgentKernelClient.proxyPreviewHttp` (supporting both Android Local Unix Domain Socket and
/// Remote LAN/Tailscale hosts!) and injects the Inspect-to-Prompt + `console.error` bridge.
///
/// Authenticates via an `HttpOnly; SameSite=Lax; Path=/` loopback session cookie minted on
/// initial `/__gb_auth_<secret>` navigation (`302 Location: /`), so SPA routers see clean `/`
/// paths and 2nd-hop ES module imports (`a.js -> b.js`) never fail Referer prefix checks!
Future<LivePortLoopbackProxy?> startLivePortLoopbackProxy({
  required AgentKernelClient client,
  required int targetPort,
  required String inspectorScript,
}) async {
  try {
    final rng = math.Random.secure();
    final tokenBytes = List<int>.generate(16, (_) => rng.nextInt(256));
    final secretToken = base64UrlEncode(tokenBytes).replaceAll('=', '');
    final secretPrefix = '__gb_$secretToken';
    final bootstrapPath = '/__gb_auth_$secretToken';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest req) async {
      try {
        var reqPath = req.uri.path;
        final cookieHeader = '__gb_lp=$secretToken; Path=/; HttpOnly; SameSite=Lax';
        if (reqPath == bootstrapPath || reqPath.startsWith('$bootstrapPath/')) {
          final rest = reqPath.length > bootstrapPath.length
              ? reqPath.substring(bootstrapPath.length)
              : '/';
          final redirectTarget = sanitizeLoopbackRedirectTarget(
            rest,
            rawQuery: req.uri.hasQuery ? req.uri.query : null,
          );
          req.response.statusCode = HttpStatus.found;
          req.response.headers.add(HttpHeaders.setCookieHeader, cookieHeader);
          req.response.headers.set(HttpHeaders.locationHeader, redirectTarget);
          req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
          await req.response.close();
          return;
        }

        final prefixWithSlash = '/$secretPrefix/';
        final prefixExact = '/$secretPrefix';
        if (reqPath.startsWith(prefixWithSlash)) {
          reqPath = '/${reqPath.substring(prefixWithSlash.length)}';
          req.response.headers.add(HttpHeaders.setCookieHeader, cookieHeader);
        } else if (reqPath == prefixExact) {
          reqPath = '/';
          req.response.headers.add(HttpHeaders.setCookieHeader, cookieHeader);
        } else if (!_hasValidLoopbackCookie(req, secretToken)) {
          final referer = req.headers.value(HttpHeaders.refererHeader) ?? '';
          if (referer.contains(secretToken)) {
            req.response.headers.add(HttpHeaders.setCookieHeader, cookieHeader);
          } else {
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
            return;
          }
        }

        Uint8List? bodyBytes;
        if (req.method != 'GET' && req.method != 'HEAD') {
          if (req.contentLength > livePortProxyMaxRequestBodyBytes) {
            await _rejectPayloadTooLarge(req);
            return;
          }
          final bodyCompleter = Completer<Uint8List?>();
          final drainCompleter = Completer<void>();
          final builder = BytesBuilder(copy: false);
          var totalBytes = 0;
          var exceededLimit = false;
          late final StreamSubscription<Uint8List> reqSub;
          reqSub = req.listen(
            (chunk) {
              if (exceededLimit) return;
              totalBytes += chunk.length;
              if (totalBytes > livePortProxyMaxRequestBodyBytes) {
                exceededLimit = true;
                builder.clear();
                if (!bodyCompleter.isCompleted) {
                  bodyCompleter.complete(null);
                }
                return;
              }
              builder.add(chunk);
            },
            onError: (Object err, StackTrace st) {
              if (!drainCompleter.isCompleted) drainCompleter.complete();
              if (!bodyCompleter.isCompleted) {
                if (exceededLimit) {
                  bodyCompleter.complete(null);
                } else {
                  bodyCompleter.completeError(err, st);
                }
              }
            },
            onDone: () {
              if (!drainCompleter.isCompleted) drainCompleter.complete();
              if (!bodyCompleter.isCompleted) {
                bodyCompleter.complete(exceededLimit ? null : builder.takeBytes());
              }
            },
            cancelOnError: true,
          );
          final collected = await bodyCompleter.future;
          if (exceededLimit) {
            req.response.statusCode = HttpStatus.requestEntityTooLarge;
            req.response.persistentConnection = false;
            req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
            req.response.headers.set(HttpHeaders.connectionHeader, 'close');
            req.response.contentLength = 0;
            await req.response.flush();
            // Briefly discard remaining in-flight bytes (up to 500ms) before closing so
            // the client reliably receives the 413 response instead of a premature TCP RST.
            final drainTimer = Timer(const Duration(milliseconds: 500), () {
              if (!drainCompleter.isCompleted) drainCompleter.complete();
            });
            await drainCompleter.future;
            drainTimer.cancel();
            unawaited(reqSub.cancel());
            await req.response.close();
            return;
          }
          bodyBytes = collected;
        }

        final proxied = await client.proxyPreviewHttp(
          targetPort,
          reqPath,
          method: req.method,
          rawQuery: req.uri.hasQuery ? req.uri.query : null,
          bodyBytes: bodyBytes,
          contentType: req.headers.contentType?.toString(),
        );

        req.response.statusCode = proxied.statusCode;
        final ctLower = proxied.contentType.toLowerCase();
        req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        final safeLocation = sanitizeLivePortProxyLocation(
          proxied.upstreamLocation,
          proxyPort: server.port,
          targetPort: targetPort,
        );
        if (safeLocation != null) {
          req.response.headers.set(HttpHeaders.locationHeader, safeLocation);
        }

        if (ctLower.contains('text/html') && inspectorScript.isNotEmpty) {
          var html = utf8.decode(proxied.bytes, allowMalformed: true);
          final baseAndScript = '<script>$inspectorScript</script>';
          final headIdx = html.toLowerCase().indexOf('</head>');
          if (headIdx >= 0) {
            html = '${html.substring(0, headIdx)}$baseAndScript${html.substring(headIdx)}';
          } else {
            html = '$baseAndScript$html';
          }
          final outBytes = utf8.encode(html);
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/html; charset=utf-8');
          req.response.contentLength = outBytes.length;
          req.response.add(outBytes);
        } else {
          req.response.headers.set(HttpHeaders.contentTypeHeader, proxied.contentType);
          req.response.contentLength = proxied.bytes.length;
          req.response.add(proxied.bytes);
        }
        await req.response.close();
      } catch (e) {
        try {
          req.response.statusCode = HttpStatus.badGateway;
          req.response.headers.contentType = ContentType.html;
          req.response.write(
            '<!doctype html><html><body style="font-family:sans-serif;padding:20px;color:#ef4444">'
            '<h3>无法访问端口 :$targetPort</h3><p>${const HtmlEscape().convert(e.toString())}</p>'
            '</body></html>',
          );
          await req.response.close();
        } catch (_) {}
      }
    });
    return _IoLivePortLoopbackProxy(
      server: server,
      secretToken: secretToken,
      targetPort: targetPort,
    );
  } catch (_) {
    return null;
  }
}
