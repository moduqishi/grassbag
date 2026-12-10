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
    required this.secretPrefix,
    required this.targetPort,
  });

  final HttpServer server;
  final String secretPrefix;

  @override
  final int targetPort;

  @override
  String get rootUrl => 'http://127.0.0.1:${server.port}/$secretPrefix/';

  @override
  Future<void> dispose() async {
    try {
      await server.close(force: true);
    } catch (_) {}
  }
}

/// Starts an ephemeral `127.0.0.1:0` loopback HTTP adapter inside the Flutter process that
/// transparently tunnels WebView requests (HTML, ES modules, CSS, images, API calls) over
/// `GbridgeClient.proxyPreviewHttp` (supporting both Android Local Unix Domain Socket and
/// Remote LAN/Tailscale hosts!) and injects the Inspect-to-Prompt + `console.error` bridge.
Future<LivePortLoopbackProxy?> startLivePortLoopbackProxy({
  required GbridgeClient client,
  required int targetPort,
  required String inspectorScript,
}) async {
  try {
    final rng = math.Random.secure();
    final tokenBytes = List<int>.generate(12, (_) => rng.nextInt(256));
    final secretPrefix = '__gb_${base64UrlEncode(tokenBytes).replaceAll('=', '')}';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest req) async {
      try {
        var reqPath = req.uri.path;
        // Requests to root-relative `/assets/...` from inside the previewed page use Referer
        // or direct fallback when the browser resolves relative to `http://127.0.0.1:<localPort>/`.
        final prefixWithSlash = '/$secretPrefix/';
        final prefixExact = '/$secretPrefix';
        if (reqPath.startsWith(prefixWithSlash)) {
          reqPath = '/${reqPath.substring(prefixWithSlash.length)}';
        } else if (reqPath == prefixExact) {
          reqPath = '/';
        } else {
          final referer = req.headers.value(HttpHeaders.refererHeader) ?? '';
          if (!referer.contains(secretPrefix)) {
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
            return;
          }
        }

        Uint8List? bodyBytes;
        if (req.method != 'GET' && req.method != 'HEAD') {
          final builder = BytesBuilder(copy: false);
          await for (final chunk in req) {
            builder.add(chunk);
            if (builder.length > 16 * 1024 * 1024) break;
          }
          bodyBytes = builder.takeBytes();
        }

        final proxied = await client.proxyPreviewHttp(
          targetPort,
          reqPath,
          method: req.method,
          query: req.uri.queryParameters.isEmpty ? null : req.uri.queryParameters,
          bodyBytes: bodyBytes,
          contentType: req.headers.contentType?.toString(),
        );

        req.response.statusCode = proxied.statusCode;
        final ctLower = proxied.contentType.toLowerCase();
        req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        if (proxied.upstreamLocation != null && proxied.upstreamLocation!.isNotEmpty) {
          final loc = proxied.upstreamLocation!;
          final rewritten = loc.startsWith('/') ? '/$secretPrefix$loc' : loc;
          req.response.headers.set(HttpHeaders.locationHeader, rewritten);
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
      secretPrefix: secretPrefix,
      targetPort: targetPort,
    );
  } catch (_) {
    return null;
  }
}
