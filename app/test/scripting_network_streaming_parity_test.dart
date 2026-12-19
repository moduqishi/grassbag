import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/scripting_webview_bridge.dart';
import 'package:webview_flutter/webview_flutter.dart' as wv;

class _RecordingWebViewController implements wv.WebViewController {
  final List<({Uri uri, wv.LoadRequestMethod method, Map<String, String> headers, Uint8List? body})>
      requests = <({Uri uri, wv.LoadRequestMethod method, Map<String, String> headers, Uint8List? body})>[];
  final List<String> runScripts = <String>[];
  final List<String?> userAgents = <String?>[];
  Future<Object> Function(String script)? onRunJsReturningResult;

  @override
  Future<void> loadRequest(
    Uri uri, {
    wv.LoadRequestMethod method = wv.LoadRequestMethod.get,
    Map<String, String> headers = const <String, String>{},
    Uint8List? body,
  }) async {
    requests.add((
      uri: uri,
      method: method,
      headers: Map<String, String>.from(headers),
      body: body,
    ));
  }

  @override
  Future<void> loadHtmlString(String html, {String? baseUrl}) async {}

  @override
  Future<void> runJavaScript(String javaScript) async {
    runScripts.add(javaScript);
  }

  @override
  Future<Object> runJavaScriptReturningResult(String javaScript) async {
    runScripts.add(javaScript);
    final handler = onRunJsReturningResult;
    if (handler != null) return handler(javaScript);
    return 'null';
  }

  @override
  Future<void> setJavaScriptMode(wv.JavaScriptMode javaScriptMode) async {}

  @override
  Future<void> setUserAgent(String? userAgent) async {
    userAgents.add(userAgent);
  }

  @override
  Future<String?> getTitle() async => 'Recorded Title';

  @override
  Future<bool> canGoBack() async => false;

  @override
  Future<bool> canGoForward() async => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

ScriptingEngine _createTestEngine() {
  return ScriptingEngine(
    files: const <String, String>{'index.tsx': 'export const ok = true;'},
    entryFile: 'index.tsx',
    hostBindingsBuilder: (_) => const <String, Object?>{},
  );
}

void main() {
  group('MiniAppSseParser WHATWG framing', () {
    test('parses BOM, CRLF/CR/LF, multi-line data, custom event, id, retry, comments, and split UTF-8', () {
      final events = <MiniAppSseEvent>[];
      final comments = <String>[];
      final retries = <int>[];

      final parser = MiniAppSseParser(
        origin: 'https://api.example.com',
        onEvent: events.add,
        onComment: comments.add,
        onRetryChanged: retries.add,
      );

      // UTF-8 BOM + comment + retry + custom event + multi-line data with CJK split across bytes
      final rawPayload = '\uFEFF: heartbeat\r\n'
          'retry: 2500\r\n'
          'retry: invalid-ms\n'
          'id: evt-1\r'
          'event: token\r\n'
          'data: 你好\n'
          'data: 世界\r\n'
          '\r\n'
          'id: bad\u0000id\n'
          'data: second line\n\n';
      final bytes = utf8.encode(rawPayload);

      // Feed 2 bytes at a time to stress-test multi-byte UTF-8 and \r\n chunk boundaries.
      for (var i = 0; i < bytes.length; i += 2) {
        final end = (i + 2 > bytes.length) ? bytes.length : i + 2;
        parser.addBytes(bytes.sublist(i, end));
      }
      parser.close();

      expect(comments, [' heartbeat']);
      expect(retries, [2500]);
      expect(events, hasLength(2));

      expect(events[0].type, 'token');
      expect(events[0].data, '你好\n世界');
      expect(events[0].id, 'evt-1');
      expect(events[0].lastEventId, 'evt-1');
      expect(events[0].retryMs, 2500);
      expect(events[0].origin, 'https://api.example.com');

      // id containing NUL is ignored so lastEventId stays 'evt-1'
      expect(events[1].type, 'message');
      expect(events[1].data, 'second line');
      expect(events[1].lastEventId, 'evt-1');
    });

    test('enforces single-frame maxEventBytes cap', () {
      final parser = MiniAppSseParser(
        onEvent: (_) {},
        maxEventBytes: 32,
      );
      expect(
        () => parser.addText('data: ${'a' * 64}\n\n'),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('MiniAppEventSourceHandle real HttpServer SSE', () {
    test('streams progressive multi-line SSE events with headers and Last-Event-ID', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      String? seenAccept;
      String? seenLastEventId;
      String? seenCustomHeader;
      final allowSecondEvent = Completer<void>();

      server.listen((req) async {
        seenAccept = req.headers.value(HttpHeaders.acceptHeader);
        seenLastEventId = req.headers.value('last-event-id');
        seenCustomHeader = req.headers.value('x-api-key');

        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
        req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
        req.response.bufferOutput = false;

        req.response.write(': welcome\n');
        req.response.write('id: 101\n');
        req.response.write('event: delta\n');
        req.response.write('data: chunk-1-a\n');
        req.response.write('data: chunk-1-b\n\n');
        await req.response.flush();

        // Wait until client actually received event #1 before sending event #2!
        await allowSecondEvent.future.timeout(const Duration(seconds: 5));

        req.response.write('id: 102\n');
        req.response.write('retry: 1500\n');
        req.response.write('data: done\n\n');
        await req.response.flush();
        await req.response.close();
      });

      final opened = Completer<void>();
      final firstEvent = Completer<MiniAppSseEvent>();
      final closed = Completer<void>();
      final events = <MiniAppSseEvent>[];
      final comments = <String>[];
      final errors = <String>[];

      final es = MiniAppEventSourceHandle.connect(
        'http://127.0.0.1:${server.port}/sse',
        headers: const {'X-API-Key': 'secret-token'},
        lastEventId: '100',
        withCredentials: true,
        onOpen: () {
          if (!opened.isCompleted) opened.complete();
        },
        onComment: comments.add,
        onEvent: (ev) {
          events.add(ev);
          if (events.length == 1 && !firstEvent.isCompleted) {
            firstEvent.complete(ev);
            allowSecondEvent.complete();
          }
        },
        onError: errors.add,
        onClose: () {
          if (!closed.isCompleted) closed.complete();
        },
      );

      await opened.future.timeout(const Duration(seconds: 5));
      final ev1 = await firstEvent.future.timeout(const Duration(seconds: 5));
      expect(ev1.type, 'delta');
      expect(ev1.data, 'chunk-1-a\nchunk-1-b');
      expect(ev1.id, '101');
      expect(es.readyState, MiniAppEventSourceHandle.open);

      await closed.future.timeout(const Duration(seconds: 5));
      expect(errors, isEmpty);
      expect(comments, [' welcome']);
      expect(events, hasLength(2));
      expect(events[1].type, 'message');
      expect(events[1].data, 'done');
      expect(events[1].lastEventId, '102');
      expect(es.lastEventId, '102');
      expect(es.retryMs, 1500);
      expect(es.readyState, MiniAppEventSourceHandle.closed);
      expect(seenAccept, 'text/event-stream');
      expect(seenLastEventId, '100');
      expect(seenCustomHeader, 'secret-token');
    });

    test('close() immediately disconnects live infinite SSE stream without hanging', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      final serverSawDisconnect = Completer<void>();
      server.listen((Socket socket) {
        var responded = false;
        socket.listen(
          (List<int> _) {
            if (responded) return;
            responded = true;
            const firstChunk = 'data: first\n\n';
            final hexLen = utf8.encode(firstChunk).length.toRadixString(16);
            socket.write(
              'HTTP/1.1 200 OK\r\n'
              'Content-Type: text/event-stream; charset=utf-8\r\n'
              'Transfer-Encoding: chunked\r\n'
              '\r\n'
              '$hexLen\r\n$firstChunk\r\n',
            );
            unawaited(socket.flush());
          },
          onError: (_) {
            if (!serverSawDisconnect.isCompleted) serverSawDisconnect.complete();
          },
          onDone: () {
            if (!serverSawDisconnect.isCompleted) serverSawDisconnect.complete();
            unawaited(socket.close());
          },
        );
      });

      final gotFirst = Completer<void>();
      final closed = Completer<void>();
      final es = MiniAppEventSourceHandle.connect(
        'http://127.0.0.1:${server.port}/infinite-sse',
        onEvent: (ev) {
          if (ev.data == 'first' && !gotFirst.isCompleted) {
            gotFirst.complete();
          }
        },
        onClose: () {
          if (!closed.isCompleted) closed.complete();
        },
      );

      await gotFirst.future.timeout(const Duration(seconds: 5));
      es.close();
      expect(es.readyState, MiniAppEventSourceHandle.closed);
      await closed.future.timeout(const Duration(seconds: 2));
      await serverSawDisconnect.future.timeout(const Duration(seconds: 3));
    });

    test('AbortSignal aborts EventSource and SSRF link-local targets are blocked', () async {
      final errCompleter = Completer<String>();
      final closeCompleter = Completer<void>();
      MiniAppEventSourceHandle.connect(
        'http://169.254.169.254/latest/meta-data/',
        onError: (err) {
          if (!errCompleter.isCompleted) errCompleter.complete(err);
        },
        onClose: () {
          if (!closeCompleter.isCompleted) closeCompleter.complete();
        },
      );
      final err = await errCompleter.future.timeout(const Duration(seconds: 3));
      await closeCompleter.future.timeout(const Duration(seconds: 3));
      expect(err, contains('安全策略拦截'));

      final signal = MiniAppAbortSignal()..abort(StateError('pre-aborted'));
      final abortedClosed = Completer<void>();
      final es = MiniAppEventSourceHandle.connect(
        'http://127.0.0.1:9/never-connect',
        signal: signal,
        onClose: () {
          if (!abortedClosed.isCompleted) abortedClosed.complete();
        },
      );
      await abortedClosed.future.timeout(const Duration(seconds: 2));
      expect(es.readyState, MiniAppEventSourceHandle.closed);
    });
  });

  group('openStreamingRequest / fetchStream chunked streaming & security', () {
    test('delivers chunks progressively before response completes', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final allowChunk2 = Completer<void>();
      String? seenMethod;
      String? seenBody;

      server.listen((req) async {
        seenMethod = req.method;
        seenBody = await utf8.decoder.bind(req).join();
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType('application', 'x-ndjson', charset: 'utf-8');
        req.response.bufferOutput = false;

        req.response.write('{"step":1}\n');
        await req.response.flush();

        // Only emit chunk 2 after client confirms chunk 1 arrived!
        await allowChunk2.future.timeout(const Duration(seconds: 5));

        req.response.write('{"step":2}\n');
        await req.response.flush();
        await req.response.close();
      });

      final resp = await fetchStream(
        'http://127.0.0.1:${server.port}/ndjson',
        method: 'POST',
        headers: const {'Content-Type': 'application/json'},
        bodyBytes: Uint8List.fromList(utf8.encode('{"prompt":"hi"}')),
      );

      expect(resp.ok, isTrue);
      expect(resp.status, 200);
      expect(resp.headers['content-type'], contains('application/x-ndjson'));

      final received = <String>[];
      await for (final chunk in resp.bodyStream.timeout(const Duration(seconds: 5))) {
        final text = utf8.decode(chunk);
        received.add(text);
        if (received.join().contains('"step":1') && !allowChunk2.isCompleted) {
          allowChunk2.complete();
        }
      }

      expect(seenMethod, 'POST');
      expect(seenBody, '{"prompt":"hi"}');
      expect(received.join(), '{"step":1}\n{"step":2}\n');
      expect(resp.isClosed, isTrue);
    });

    test('AbortSignal and maxTotalBytes terminate streaming immediately', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        req.response.statusCode = 200;
        req.response.bufferOutput = false;
        if (req.uri.path == '/oversize') {
          req.response.add(Uint8List(128));
          await req.response.flush();
          await req.response.close();
        } else {
          req.response.write('part-1');
          await req.response.flush();
          // Keep open until aborted.
        }
      });

      // 1) maxTotalBytes enforcement
      final oversizeResp = await openStreamingRequest(
        'http://127.0.0.1:${server.port}/oversize',
        maxTotalBytes: 64,
      );
      await expectLater(
        oversizeResp.bodyStream.toList(),
        throwsA(isA<StateError>()),
      );
      expect(oversizeResp.isClosed, isTrue);

      // 2) AbortSignal mid-stream
      final signal = MiniAppAbortSignal();
      final liveResp = await openStreamingRequest(
        'http://127.0.0.1:${server.port}/hold',
        signal: signal,
      );
      final firstChunk = Completer<String>();
      final streamErr = Completer<Object>();
      liveResp.bodyStream.listen(
        (chunk) {
          if (!firstChunk.isCompleted) {
            firstChunk.complete(utf8.decode(chunk));
            signal.abort(StateError('user-cancelled'));
          }
        },
        onError: (Object err) {
          if (!streamErr.isCompleted) streamErr.complete(err);
        },
      );
      expect(await firstChunk.future.timeout(const Duration(seconds: 3)), 'part-1');
      expect(await streamErr.future.timeout(const Duration(seconds: 3)), isA<StateError>());
      expect(liveResp.isClosed, isTrue);
    });

    test('enforces SSRF initial, DNS fail-closed, and external-to-loopback redirect guards', () async {
      await expectLater(
        () => openStreamingRequest('http://169.254.169.254/latest/meta-data/'),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        () => openStreamingRequest(
          'http://rebind.example.invalid/stream',
          hostResolver: (_) async => [InternetAddress('169.254.169.254')],
        ),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        () => openStreamingRequest(
          'http://nx.example.invalid/stream',
          hostResolver: (_) async => throw const SocketException('NXDOMAIN'),
        ),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        () => openStreamingRequest(
          'https://127.0.0.1/script.tsx',
          scriptImport: true,
        ),
        throwsA(isA<StateError>()),
      );

      // Redirect from external host to loopback must be blocked
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.statusCode = 302;
        req.response.headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:${server.port}/internal',
        );
        await req.response.close();
      });

      await expectLater(
        () => openStreamingRequest(
          'http://127.0.0.1:${server.port}/start',
          treatInitialHostAsExternalForTest: true,
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('GbScriptingWebViewSession enhanced bridge protocol', () {
    test('decodeJavaScriptResult & evaluateJavaScript return structured values', () async {
      expect(GbScriptingWebViewSession.decodeJavaScriptResult('null'), isNull);
      expect(GbScriptingWebViewSession.decodeJavaScriptResult('undefined'), isNull);
      expect(GbScriptingWebViewSession.decodeJavaScriptResult('true'), isTrue);
      expect(GbScriptingWebViewSession.decodeJavaScriptResult('false'), isFalse);
      expect(GbScriptingWebViewSession.decodeJavaScriptResult('42'), 42);
      expect(GbScriptingWebViewSession.decodeJavaScriptResult('3.5'), 3.5);
      expect(GbScriptingWebViewSession.decodeJavaScriptResult('"hello"'), 'hello');
      expect(
        GbScriptingWebViewSession.decodeJavaScriptResult('{"ok":true,"items":[1,2]}'),
        <String, Object?>{'ok': true, 'items': [1, 2]},
      );

      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final ctrl = _RecordingWebViewController()
        ..onRunJsReturningResult = (script) async {
          if (script.contains('getUser')) return '{"id":7,"role":"admin"}';
          if (script.contains('count')) return '128';
          return 'true';
        };
      final session = GbScriptingWebViewSession(engine: engine);
      addTearDown(session.dispose);
      session.attachPlatformController(ctrl);
      await Future<void>.delayed(Duration.zero);

      expect(
        await session.evaluateJavaScript('window.getUser()'),
        <String, Object?>{'id': 7, 'role': 'admin'},
      );
      expect(await session.evaluateJavaScript('window.count()'), 128);
      expect(await session.evaluateJavaScript('window.isReady()'), isTrue);

      // Headless structured evaluation
      final headless = GbScriptingWebViewSession(
        engine: engine,
        options: const {'customUserAgent': 'GrassBag-Agent/2.0'},
      );
      addTearDown(headless.dispose);
      await headless.loadHTML('<html><head><title>Demo</title></head><body></body></html>');
      expect(await headless.evaluateJavaScript('document.title'), 'Demo');
      expect(await headless.evaluateJavaScript('navigator.userAgent'), 'GrassBag-Agent/2.0');
      expect(
        await headless.evaluateJavaScript('JSON.stringify({"a":1})'),
        <String, Object?>{'a': 1},
      );
    });

    test('custom User-Agent and sanitized headers merge on loadURL and loadRequest', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final ctrl = _RecordingWebViewController();
      final session = GbScriptingWebViewSession(
        engine: engine,
        options: const <String, Object?>{
          'customUserAgent': 'GrassBag-UA/1.0\r\nInjected: bad',
          'headers': <String, Object?>{
            'X-App': 'GrassBag',
            'Bad\r\nHeader': 'drop-me',
            'X-Safe': 'ok\r\nvalue',
          },
        },
      );
      addTearDown(session.dispose);
      session.attachPlatformController(ctrl);
      await Future<void>.delayed(Duration.zero);

      expect(session.customUserAgent, 'GrassBag-UA/1.0Injected: bad');
      expect(session.getCustomHeaders(), const <String, String>{
        'X-App': 'GrassBag',
        'X-Safe': 'okvalue',
      });

      final jsObj = session.toJsObject();
      final loadRequestFn = jsObj['loadRequest']! as ScriptingCallable;
      final rawRes = await loadRequestFn.callAsync([
        <String, Object?>{
          'url': 'https://example.com/login',
          'method': 'POST',
          'headers': const {'X-Req': '123', 'X-App': 'Override'},
          'body': 'a=1',
        },
      ]);
      final ok = rawRes is ScriptingPromise ? await rawRes.future : rawRes;
      expect(ok, isTrue);
      expect(ctrl.requests, hasLength(1));
      expect(ctrl.requests.single.uri.toString(), 'https://example.com/login');
      expect(ctrl.requests.single.method, wv.LoadRequestMethod.post);
      expect(ctrl.requests.single.headers, const <String, String>{
        'X-App': 'Override',
        'X-Safe': 'okvalue',
        'X-Req': '123',
      });
      expect(utf8.decode(ctrl.requests.single.body!), 'a=1');
    });

    test('bidirectional postMessage enforces cross-origin isolation and targetOrigin', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final ctrl = _RecordingWebViewController();
      final session = GbScriptingWebViewSession(engine: engine);
      addTearDown(session.dispose);
      session.attachPlatformController(ctrl);
      await Future<void>.delayed(Duration.zero);

      await session.loadURL('https://app.example.com/home');
      ctrl.runScripts.clear();

      // Trusted origin succeeds
      expect(
        await session.postMessage(
          const {'type': 'ping', 'seq': 1},
          channel: 'chat',
          targetOrigin: 'https://app.example.com',
        ),
        isTrue,
      );
      expect(ctrl.runScripts, hasLength(1));
      expect(ctrl.runScripts.single, contains('__gbWvDispatchHostMessage'));
      expect(ctrl.runScripts.single, contains('"seq":1'));

      // Mismatched targetOrigin rejected fail-closed
      ctrl.runScripts.clear();
      expect(
        await session.postMessage(
          const {'secret': 'nope'},
          targetOrigin: 'https://other.example.com',
        ),
        isFalse,
      );
      expect(ctrl.runScripts, isEmpty);

      // Cross-origin navigation makes current page untrusted -> postMessage blocked
      await session.onPlatformPageStarted('https://evil.example.net/phish');
      ctrl.runScripts.clear();
      expect(await session.postMessage(const {'secret': 'nope'}), isFalse);
      expect(ctrl.runScripts, isEmpty);
    });

    test('cookie helpers align with native webview.getCookies/setCookies/clearCookies safely', () async {
      final parsed = GbScriptingWebViewSession.parseCookieHeader(
        'sid=abc123; theme=dark; token=a=b=c',
        url: 'https://auth.example.com/panel',
      );
      expect(parsed, hasLength(3));
      expect(parsed[0]['name'], 'sid');
      expect(parsed[0]['value'], 'abc123');
      expect(parsed[0]['domain'], 'auth.example.com');
      expect(parsed[0]['secure'], isTrue);
      expect(parsed[2]['value'], 'a=b=c');

      expect(
        GbScriptingWebViewSession.formatCookieHeader(parsed),
        'sid=abc123; theme=dark; token=a=b=c',
      );
      expect(
        GbScriptingWebViewSession.formatSetCookieHeader(const {
          'name': 'sid',
          'value': 'xyz',
          'path': '/',
          'domain': 'auth.example.com',
          'secure': true,
          'httpOnly': true,
          'sameSite': 'Lax',
        }),
        'sid=xyz; Path=/; Domain=auth.example.com; Secure; HttpOnly; SameSite=Lax',
      );

      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final nativeGetCalls = <String>[];
      final nativeSetCalls = <({String url, String header})>[];
      var nativeClearCount = 0;

      final session = GbScriptingWebViewSession(
        engine: engine,
        nativeGetCookies: (u) async {
          nativeGetCalls.add(u);
          return 'session_id=native_42; pref=compact';
        },
        nativeSetCookies: (u, h) async {
          nativeSetCalls.add((url: u, header: h));
          return true;
        },
        nativeClearCookies: () async {
          nativeClearCount++;
          return true;
        },
      );
      addTearDown(session.dispose);

      await session.loadURL('https://auth.example.com/dashboard');
      final fetched = await session.getCookies(targetUrl: 'https://auth.example.com/dashboard');
      expect(nativeGetCalls, ['https://auth.example.com/dashboard']);
      expect(fetched.map((c) => c['name']).toList(), containsAll(['session_id', 'pref']));

      // Unsafe/SSRF targets must NEVER invoke nativeGetCookies or nativeSetCookies
      nativeGetCalls.clear();
      await session.getCookies(targetUrl: 'http://169.254.169.254/latest');
      await session.getCookies(targetUrl: 'file:///etc/passwd');
      expect(nativeGetCalls, isEmpty);

      final setOk = await session.setCookies(
        const {'name': 'csrf', 'value': 'tok99', 'path': '/', 'secure': true},
        targetUrl: 'https://auth.example.com/dashboard',
      );
      expect(setOk, isTrue);
      expect(nativeSetCalls, hasLength(1));
      expect(nativeSetCalls.single.url, 'https://auth.example.com/dashboard');
      expect(nativeSetCalls.single.header, 'csrf=tok99; Path=/; Secure');

      final cleared = await session.clearCookies();
      expect(cleared, isTrue);
      expect(nativeClearCount, 1);
      expect(session.cookies, isEmpty);
    });
  });
}
