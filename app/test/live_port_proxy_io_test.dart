import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/ui/common/live_port_proxy_io.dart';

void main() {
  group('sanitizeLoopbackRedirectTarget', () {
    test('preserves safe same-origin paths and queries', () {
      expect(sanitizeLoopbackRedirectTarget('/'), '/');
      expect(sanitizeLoopbackRedirectTarget('/dashboard'), '/dashboard');
      expect(
        sanitizeLoopbackRedirectTarget('/app/logs', rawQuery: 'tab=1&filter=err'),
        '/app/logs?tab=1&filter=err',
      );
      expect(sanitizeLoopbackRedirectTarget('/', rawQuery: 'a=1'), '/?a=1');
    });

    test('blocks protocol-relative, backslash, external, and control-char redirect targets', () {
      expect(sanitizeLoopbackRedirectTarget('//evil.example'), '/');
      expect(sanitizeLoopbackRedirectTarget('///evil.example/path', rawQuery: 'x=1'), '/');
      expect(sanitizeLoopbackRedirectTarget(r'/\evil.example'), '/');
      expect(sanitizeLoopbackRedirectTarget(r'/safe\..\evil'), '/');
      expect(sanitizeLoopbackRedirectTarget('https://evil.example'), '/');
      expect(sanitizeLoopbackRedirectTarget('evil.example'), '/');
      expect(sanitizeLoopbackRedirectTarget(''), '/');
      expect(sanitizeLoopbackRedirectTarget('/\t/evil.example'), '/');
      expect(sanitizeLoopbackRedirectTarget('/ok\r\nLocation: https://evil.example'), '/');
      expect(
        sanitizeLoopbackRedirectTarget('/ok', rawQuery: 'a=1\r\nX-Injected: 1'),
        '/ok',
      );
    });
  });

  group('startLivePortLoopbackProxy security guards', () {
    late HttpServer upstreamBridge;
    late List<({String method, String path, int bodyLength})> upstreamCalls;
    late GbridgeClient client;
    late LivePortLoopbackProxy proxy;
    late HttpClient http;

    setUp(() async {
      upstreamCalls = <({String method, String path, int bodyLength})>[];
      upstreamBridge = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstreamBridge.listen((HttpRequest req) async {
        final body = await req.fold<BytesBuilder>(
          BytesBuilder(copy: false),
          (b, chunk) => b..add(chunk),
        );
        upstreamCalls.add((
          method: req.method,
          path: req.uri.toString(),
          bodyLength: body.length,
        ));
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.text;
        req.response.write('upstream-ok:${body.length}');
        await req.response.close();
      });

      client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${upstreamBridge.port}'),
          token: 'test-token',
        ),
      );

      final started = await startLivePortLoopbackProxy(
        client: client,
        targetPort: 5173,
        inspectorScript: '',
      );
      expect(started, isNotNull);
      proxy = started!;
      http = HttpClient();
    });

    tearDown(() async {
      http.close(force: true);
      await proxy.dispose();
      client.dispose();
      await upstreamBridge.close(force: true);
    });

    Future<Cookie> fetchBootstrapCookie() async {
      final req = await http.getUrl(Uri.parse(proxy.rootUrl));
      req.followRedirects = false;
      final res = await req.close();
      expect(res.statusCode, HttpStatus.found);
      final cookie = res.cookies.firstWhere((c) => c.name == '__gb_lp');
      await res.drain<void>();
      return cookie;
    }

    test('blocks protocol-relative open redirect on /__gb_auth_<token>//evil.example', () async {
      final rootUri = Uri.parse(proxy.rootUrl);

      // Direct double-slash protocol-relative path
      final req1 = await http.getUrl(Uri.parse('${proxy.rootUrl}//evil.example'));
      req1.followRedirects = false;
      final res1 = await req1.close();
      expect(res1.statusCode, HttpStatus.found);
      expect(res1.headers.value(HttpHeaders.locationHeader), '/');
      await res1.drain<void>();

      // Percent-encoded slash and backslash bypass attempts
      final req2 = await http.getUrl(Uri.parse('${proxy.rootUrl}/%2Fevil.example'));
      req2.followRedirects = false;
      final res2 = await req2.close();
      expect(res2.statusCode, HttpStatus.found);
      expect(res2.headers.value(HttpHeaders.locationHeader), '/');
      await res2.drain<void>();

      final req3 = await http.getUrl(Uri.parse('${proxy.rootUrl}/%5Cevil.example'));
      req3.followRedirects = false;
      final res3 = await req3.close();
      expect(res3.statusCode, HttpStatus.found);
      expect(res3.headers.value(HttpHeaders.locationHeader), '/');
      await res3.drain<void>();

      // Raw TCP request with literal `/\evil.example` (bypassing client URI normalization)
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, rootUri.port);
      addTearDown(socket.destroy);
      socket.write(
        'GET ${rootUri.path}/\\evil.example HTTP/1.1\r\n'
        'Host: 127.0.0.1:${rootUri.port}\r\n'
        'Connection: close\r\n\r\n',
      );
      await socket.flush();
      final rawResponse = await utf8.decodeStream(socket);
      expect(rawResponse, contains('302 Found'));
      expect(rawResponse.toLowerCase(), contains('location: /\r\n'));

      // Legitimate deep link with query still redirects properly
      final req4 = await http.getUrl(Uri.parse('${proxy.rootUrl}/app/view?tab=2'));
      req4.followRedirects = false;
      final res4 = await req4.close();
      expect(res4.statusCode, HttpStatus.found);
      expect(res4.headers.value(HttpHeaders.locationHeader), '/app/view?tab=2');
      await res4.drain<void>();

      expect(upstreamCalls, isEmpty);
    });

    test('returns 413 and does not forward upstream when Content-Length exceeds 16 MiB', () async {
      final cookie = await fetchBootstrapCookie();
      final rootUri = Uri.parse(proxy.rootUrl);
      final oversizedLength = livePortProxyMaxRequestBodyBytes + 1;

      // Send headers advertising Content-Length > 16 MiB via raw socket so we reliably
      // observe the immediate 413 response without racing socket writes.
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, rootUri.port);
      addTearDown(socket.destroy);
      socket.write(
        'POST /api/upload HTTP/1.1\r\n'
        'Host: 127.0.0.1:${rootUri.port}\r\n'
        'Cookie: __gb_lp=${cookie.value}\r\n'
        'Content-Type: application/octet-stream\r\n'
        'Content-Length: $oversizedLength\r\n'
        'Connection: close\r\n\r\n',
      );
      await socket.flush();
      final rawResponse = await utf8.decodeStream(socket);

      expect(rawResponse, contains('413'));
      expect(upstreamCalls, isEmpty);
    });

    test('returns 413 and does not forward upstream when chunked request body exceeds 16 MiB', () async {
      final cookie = await fetchBootstrapCookie();
      final rootUri = Uri.parse(proxy.rootUrl);

      final socket = await Socket.connect(InternetAddress.loopbackIPv4, rootUri.port);
      addTearDown(socket.destroy);
      // Writing to a socket closed early by the server's 413 response can surface EPIPE
      // asynchronously on `socket.done`; suppress it so the test zone stays clean.
      socket.done.catchError((Object _) {});
      final responseBytes = BytesBuilder(copy: false);
      final responseDone = Completer<String>();
      socket.listen(
        responseBytes.add,
        onError: (_) {
          if (!responseDone.isCompleted) {
            responseDone.complete(utf8.decode(responseBytes.takeBytes(), allowMalformed: true));
          }
        },
        onDone: () {
          if (!responseDone.isCompleted) {
            responseDone.complete(utf8.decode(responseBytes.takeBytes(), allowMalformed: true));
          }
        },
        cancelOnError: true,
      );

      socket.write(
        'POST /api/chunked-upload HTTP/1.1\r\n'
        'Host: 127.0.0.1:${rootUri.port}\r\n'
        'Cookie: __gb_lp=${cookie.value}\r\n'
        'Content-Type: application/octet-stream\r\n'
        'Transfer-Encoding: chunked\r\n'
        'Connection: close\r\n\r\n',
      );

      // Stream 17 MiB in 1 MiB chunks; ignore write error if server closes early after sending 413.
      final oneMiB = Uint8List(1024 * 1024);
      final chunkHeader = ascii.encode('${oneMiB.length.toRadixString(16)}\r\n');
      final crlf = ascii.encode('\r\n');
      try {
        for (var i = 0; i < 17; i++) {
          socket.add(chunkHeader);
          socket.add(oneMiB);
          socket.add(crlf);
          await socket.flush();
        }
        socket.write('0\r\n\r\n');
        await socket.flush();
      } on SocketException {
        // Expected when the proxy rejects with 413 and closes the connection mid-stream.
      }

      final rawResponse = await responseDone.future;
      expect(rawResponse, contains('413'));
      expect(upstreamCalls, isEmpty);
    });

    test('forwards normal POST request body within 16 MiB limit', () async {
      final cookie = await fetchBootstrapCookie();
      final targetUri = Uri.parse(proxy.rootUrl).replace(path: '/api/echo');
      final payload = utf8.encode('{"hello":"world"}');

      final req = await http.postUrl(targetUri);
      req.cookies.add(cookie);
      req.headers.contentType = ContentType.json;
      req.add(payload);
      final res = await req.close();
      final body = await utf8.decodeStream(res);

      expect(res.statusCode, HttpStatus.ok);
      expect(body, 'upstream-ok:${payload.length}');
      expect(upstreamCalls, hasLength(1));
      expect(upstreamCalls.single.method, 'POST');
      expect(upstreamCalls.single.bodyLength, payload.length);
    });
  });
}
