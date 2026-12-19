import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

class _CollectingSink implements Sink<List<int>> {
  final BytesBuilder _builder = BytesBuilder(copy: false);
  int chunkCount = 0;
  bool closed = false;

  @override
  void add(List<int> data) {
    chunkCount++;
    _builder.add(data);
  }

  @override
  void close() {
    closed = true;
  }

  Uint8List takeBytes() => _builder.toBytes();
}

class _ThrowingSink implements Sink<List<int>> {
  _ThrowingSink(this._errorBuilder);

  final Object Function() _errorBuilder;

  @override
  void add(List<int> data) {
    throw _errorBuilder();
  }

  @override
  void close() {}
}

void main() {
  group('GbridgeHttpTransport size tiers, downloadToSink & lifecycle hardening', () {
    test('requestJson enforces 16 MiB default cap while requestBytes allows configurable maxBytes', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final over16MiBChunk = Uint8List(1024 * 1024)..fillRange(0, 1024 * 1024, 97); // 'a'
      server.listen((req) async {
        if (req.uri.path == '/gbridge/v1/json-cl-over') {
          final declared = GbridgeHttpTransport.defaultMaxJsonBytes + 128;
          final sock = await req.response.detachSocket(writeHeaders: false);
          try {
            sock.write(
              'HTTP/1.1 200 OK\r\n'
              'Content-Type: application/json\r\n'
              'Content-Length: $declared\r\n'
              'Connection: close\r\n'
              '\r\n'
              '{"big":"',
            );
            await sock.flush();
          } catch (_) {}
          // Hold socket briefly until client rejects via Content-Length pre-check and closes.
          await Future<void>.delayed(const Duration(milliseconds: 50));
          try {
            await sock.close();
          } catch (_) {}
          return;
        }
        if (req.uri.path == '/gbridge/v1/json-stream-over') {
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          // Chunked transfer (no Content-Length) exceeding 16 MiB.
          try {
            req.response.add(utf8.encode('{"data":"'));
            for (var i = 0; i < 17; i++) {
              req.response.add(over16MiBChunk);
              await req.response.flush();
            }
            req.response.add(utf8.encode('"}'));
            await req.response.close();
          } catch (_) {}
          return;
        }
        if (req.uri.path == '/gbridge/v1/bytes-custom') {
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.binary;
          final payload = Uint8List(4096)..fillRange(0, 4096, 42);
          req.response.contentLength = payload.length;
          req.response.add(payload);
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final transport = GbridgeHttpTransport(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
      );
      addTearDown(() => transport.close(force: true));

      expect(GbridgeHttpTransport.defaultMaxJsonBytes, 16 * 1024 * 1024);
      expect(GbridgeHttpTransport.defaultMaxBytes, 64 * 1024 * 1024);

      await expectLater(
        transport.requestJson('GET', '/gbridge/v1/json-cl-over'),
        throwsA(isA<GbridgeException>()
            .having((e) => e.status, 'status', 413)
            .having((e) => e.code, 'code', 'gbridge/response_too_large')),
      );

      await expectLater(
        transport.requestJson('GET', '/gbridge/v1/json-stream-over'),
        throwsA(isA<GbridgeException>()
            .having((e) => e.status, 'status', 413)
            .having((e) => e.code, 'code', 'gbridge/response_too_large')),
      );

      // Configurable maxBytes on requestBytes rejects when cap < payload and succeeds when cap >= payload.
      await expectLater(
        transport.requestBytes('GET', '/gbridge/v1/bytes-custom', maxBytes: 1024),
        throwsA(isA<GbridgeException>()
            .having((e) => e.status, 'status', 413)
            .having((e) => e.code, 'code', 'gbridge/response_too_large')),
      );
      final okBytes = await transport.requestBytes('GET', '/gbridge/v1/bytes-custom', maxBytes: 8192);
      expect(okBytes.length, 4096);
    });

    test('downloadToSink reports progress, writes exact bytes, and aborts promptly on cancelSignal', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final chunk = Uint8List.fromList(List<int>.generate(1024, (i) => i % 251));
      server.listen((req) async {
        if (req.uri.path == '/gbridge/v1/download/full') {
          req.response.statusCode = 200;
          req.response.contentLength = chunk.length * 4;
          for (var i = 0; i < 4; i++) {
            req.response.add(chunk);
            await req.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          await req.response.close();
          return;
        }
        if (req.uri.path == '/gbridge/v1/download/slow') {
          req.response.statusCode = 200;
          req.response.contentLength = chunk.length * 20;
          try {
            for (var i = 0; i < 20; i++) {
              req.response.add(chunk);
              await req.response.flush();
              await Future<void>.delayed(const Duration(milliseconds: 60));
            }
            await req.response.close();
          } catch (_) {}
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final transport = GbridgeHttpTransport(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
      );
      addTearDown(() => transport.close(force: true));

      final sink = _CollectingSink();
      final progressEvents = <(int, int?)>[];
      final received = await transport.downloadToSink(
        'GET',
        '/gbridge/v1/download/full',
        sink,
        onProgress: (r, t) => progressEvents.add((r, t)),
      );
      expect(received, 4096);
      expect(sink.takeBytes().length, 4096);
      expect(progressEvents, isNotEmpty);
      expect(progressEvents.last.$1, 4096);
      expect(progressEvents.last.$2, 4096);
      for (var i = 1; i < progressEvents.length; i++) {
        expect(progressEvents[i].$1, greaterThanOrEqualTo(progressEvents[i - 1].$1));
      }

      // Cancel mid-stream via cancelSignal
      final cancelCompleter = Completer<void>();
      final cancelSink = _CollectingSink();
      var sawFirstChunk = false;
      await expectLater(
        transport.downloadToSink(
          'GET',
          '/gbridge/v1/download/slow',
          cancelSink,
          cancelSignal: cancelCompleter.future,
          onProgress: (r, _) {
            if (!sawFirstChunk && r >= 1024) {
              sawFirstChunk = true;
              cancelCompleter.complete();
            }
          },
        ),
        throwsA(isA<GbridgeException>().having((e) => e.code, 'code', 'gbridge/cancelled')),
      );
      expect(sawFirstChunk, isTrue);
      expect(cancelSink.takeBytes().length, lessThan(chunk.length * 20));
    });

    test('downloadToSink cancels idleTimer immediately on cancelSignal with zero leaked timers', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final holdStream = Completer<void>();
      addTearDown(() {
        if (!holdStream.isCompleted) holdStream.complete();
      });

      final chunk = Uint8List.fromList(List<int>.generate(512, (i) => i % 251));
      server.listen((req) async {
        req.response.bufferOutput = false;
        req.response.statusCode = 200;
        req.response.contentLength = chunk.length * 10;
        try {
          req.response.add(chunk);
          await req.response.flush();
          await holdStream.future;
          await req.response.close();
        } catch (_) {}
      });

      const idleTimeout = Duration(seconds: 17);
      final transport = GbridgeHttpTransport(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        timeout: idleTimeout,
      );
      addTearDown(() => transport.close(force: true));

      final createdIdleTimers = <Timer>[];
      final cancelCompleter = Completer<void>();
      final sink = _CollectingSink();

      await runZoned(
        () async {
          await expectLater(
            transport.downloadToSink(
              'GET',
              '/gbridge/v1/download/idle-cancel',
              sink,
              cancelSignal: cancelCompleter.future,
              onProgress: (r, _) {
                if (r >= chunk.length && !cancelCompleter.isCompleted) {
                  cancelCompleter.complete();
                }
              },
            ),
            throwsA(isA<GbridgeException>().having((e) => e.code, 'code', 'gbridge/cancelled')),
          );
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, f) {
            final timer = parent.createTimer(zone, duration, f);
            if (duration == idleTimeout) {
              createdIdleTimers.add(timer);
            }
            return timer;
          },
        ),
      );

      expect(createdIdleTimers, isNotEmpty, reason: 'expected downloadToSink to arm idleTimer');
      expect(
        createdIdleTimers.every((t) => !t.isActive),
        isTrue,
        reason: 'cancelling downloadToSink must cancel idleTimer immediately without leaking it',
      );
    });

    test('downloadToSink propagates synchronous sink.add and onProgress errors promptly without hanging', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final holdStream = Completer<void>();
      addTearDown(() {
        if (!holdStream.isCompleted) holdStream.complete();
      });

      final chunk = Uint8List.fromList(List<int>.generate(256, (i) => i % 251));
      server.listen((req) async {
        req.response.bufferOutput = false;
        req.response.statusCode = 200;
        req.response.contentLength = chunk.length * 10;
        try {
          req.response.add(chunk);
          await req.response.flush();
          await holdStream.future;
          await req.response.close();
        } catch (_) {}
      });

      const idleTimeout = Duration(seconds: 15);
      final transport = GbridgeHttpTransport(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        timeout: idleTimeout,
      );
      addTearDown(() => transport.close(force: true));

      // Case 1: sink.add throws synchronously
      final sinkTimers = <Timer>[];
      final swSink = Stopwatch()..start();
      await runZoned(
        () async {
          await expectLater(
            transport.downloadToSink(
              'GET',
              '/gbridge/v1/download/sink-throws',
              _ThrowingSink(() => StateError('disk full')),
            ),
            throwsA(isA<StateError>().having((e) => e.message, 'message', 'disk full')),
          );
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, f) {
            final timer = parent.createTimer(zone, duration, f);
            if (duration == idleTimeout) sinkTimers.add(timer);
            return timer;
          },
        ),
      );
      swSink.stop();
      expect(swSink.elapsedMilliseconds, lessThan(2000));
      expect(sinkTimers, isNotEmpty);
      expect(sinkTimers.every((t) => !t.isActive), isTrue);

      // Case 2: onProgress throws synchronously
      final progressTimers = <Timer>[];
      final swProgress = Stopwatch()..start();
      await runZoned(
        () async {
          await expectLater(
            transport.downloadToSink(
              'GET',
              '/gbridge/v1/download/progress-throws',
              _CollectingSink(),
              onProgress: (_, __) => throw const FormatException('bad progress callback'),
            ),
            throwsA(isA<FormatException>().having((e) => e.message, 'message', 'bad progress callback')),
          );
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, f) {
            final timer = parent.createTimer(zone, duration, f);
            if (duration == idleTimeout) progressTimers.add(timer);
            return timer;
          },
        ),
      );
      swProgress.stop();
      expect(swProgress.elapsedMilliseconds, lessThan(2000));
      expect(progressTimers, isNotEmpty);
      expect(progressTimers.every((t) => !t.isActive), isTrue);
    });

    test('downloadToSink aborts 503, 401, and 4xx error body reads immediately on cancelSignal', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final holdResponses = Completer<void>();
      addTearDown(() {
        if (!holdResponses.isCompleted) holdResponses.complete();
      });
      Completer<void>? bodyStarted;

      server.listen((req) async {
        final status = switch (req.uri.path) {
          '/gbridge/v1/err-503' => 503,
          '/gbridge/v1/err-401' => 401,
          '/gbridge/v1/err-404' => 404,
          _ => 200,
        };
        req.response.statusCode = status;
        req.response.headers.contentType = ContentType.json;
        try {
          req.response.write('{"error":{"code":"gbridge/stalled"');
          await req.response.flush();
          final started = bodyStarted;
          if (started != null && !started.isCompleted) {
            started.complete();
          }
          await holdResponses.future;
          await req.response.close();
        } catch (_) {}
      });

      final transport = GbridgeHttpTransport(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'tok-cancel-err',
        ),
      );
      addTearDown(() => transport.close(force: true));

      for (final path in const [
        '/gbridge/v1/err-503',
        '/gbridge/v1/err-401',
        '/gbridge/v1/err-404',
      ]) {
        bodyStarted = Completer<void>();
        final cancelCompleter = Completer<void>();
        final readTimers = <Timer>[];
        late Stopwatch cancelSw;

        await runZoned(
          () async {
            final fut = transport.downloadToSink(
              'GET',
              path,
              _CollectingSink(),
              cancelSignal: cancelCompleter.future,
            );
            await bodyStarted!.future;
            // Give the client a moment to enter _readResponseBytes on the stalled error body.
            await Future<void>.delayed(const Duration(milliseconds: 25));
            cancelSw = Stopwatch()..start();
            cancelCompleter.complete();
            await expectLater(
              fut,
              throwsA(isA<GbridgeException>().having((e) => e.code, 'code', 'gbridge/cancelled')),
            );
            cancelSw.stop();
          },
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, f) {
              final timer = parent.createTimer(zone, duration, f);
              if (duration == const Duration(seconds: 3)) {
                readTimers.add(timer);
              }
              return timer;
            },
          ),
        );

        expect(
          cancelSw.elapsedMilliseconds,
          lessThan(1000),
          reason: '$path error body read must abort promptly on cancelSignal instead of waiting 3s',
        );
        expect(readTimers, isNotEmpty, reason: 'expected _readResponseBytes 3s timer on $path');
        expect(
          readTimers.every((t) => !t.isActive),
          isTrue,
          reason: 'cancelling $path error body read must also cancel the 3s read timer',
        );
      }
    });

    test('requestJson, requestBytes, and requestPreview throw gbridge/client_closed if closed during exchangeAuthToken', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var retryHits = 0;
      Completer<void>? authGate;
      server.listen((req) async {
        if (req.uri.path == '/') {
          // Hold auth exchange until test closes transport.
          authGate?.complete();
          await Future<void>.delayed(const Duration(milliseconds: 60));
          req.response.statusCode = 200;
          req.response.headers.add(HttpHeaders.setCookieHeader, 'dsh-auth=fresh-cookie; Path=/');
          await req.response.close();
          return;
        }
        if (req.headers.value(HttpHeaders.cookieHeader)?.contains('dsh-auth=fresh-cookie') ?? false) {
          retryHits++;
          req.response.statusCode = 200;
          req.response.write('{"ok":true}');
          await req.response.close();
          return;
        }
        req.response.statusCode = 401;
        req.response.write('{"error":{"code":"gbridge/unauthorized","message":"auth required"}}');
        await req.response.close();
      });

      Future<void> verifyClosedDuringAuth(Future<Object?> Function(GbridgeHttpTransport) call) async {
        authGate = Completer<void>();
        final t = GbridgeHttpTransport(
          HostEndpoint.http(
            baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
            token: 'tok-123',
          ),
        );
        final fut = call(t);
        await authGate!.future;
        t.close(force: true);
        await expectLater(
          fut,
          throwsA(isA<GbridgeException>().having((e) => e.code, 'code', 'gbridge/client_closed')),
        );
      }

      await verifyClosedDuringAuth((t) => t.requestJson('GET', '/gbridge/v1/ping'));
      await verifyClosedDuringAuth((t) => t.requestBytes('GET', '/gbridge/v1/blob'));
      await verifyClosedDuringAuth((t) => t.requestPreview('GET', '/gbridge/v1/preview/5173/'));
      expect(retryHits, 0, reason: 'closed transport must never dispatch a dangling retry after auth exchange');
    });

    test('requestPreview retries transient 503 gbridge/reloading and succeeds once ready', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var attempts = 0;
      server.listen((req) async {
        attempts++;
        if (attempts == 1) {
          req.response.statusCode = 503;
          req.response.headers.contentType = ContentType.json;
          req.response.write('{"error":{"code":"gbridge/reloading","message":"reloading"}}');
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.html;
        req.response.write('<h1>preview ok</h1>');
        await req.response.close();
      });

      final transport = GbridgeHttpTransport(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
      );
      addTearDown(() => transport.close(force: true));

      final preview = await transport.requestPreview('GET', '/gbridge/v1/preview/5173/');
      expect(attempts, 2);
      expect(preview.statusCode, 200);
      expect(utf8.decode(preview.bytes), '<h1>preview ok</h1>');
    });

    test('GbridgeStreamClient sends toolOutputCoalesceMs=100 in hello and guards clearPairCode by connection epoch', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final hellos = <Map<String, dynamic>>[];
      var connNum = 0;
      final firstWsConnected = Completer<void>();
      final releaseFirstWelcome = Completer<void>();

      server.listen((req) async {
        if (!WebSocketTransformer.isUpgradeRequest(req)) {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        final ws = await WebSocketTransformer.upgrade(req);
        final myConn = ++connNum;
        ws.listen((raw) async {
          if (raw is! String) return;
          final msg = jsonDecode(raw) as Map<String, dynamic>;
          if (msg['op'] == 'hello') {
            hellos.add(msg);
            if (myConn == 1) {
              if (!firstWsConnected.isCompleted) firstWsConnected.complete();
              await releaseFirstWelcome.future;
            }
            if (ws.readyState == WebSocket.open) {
              ws.add(jsonEncode({
                'op': 'welcome',
                'v': 1,
                'bootId': 'boot-epoch-$myConn',
                'currentSeq': 1,
                'resumed': false,
                'replayedCount': 0,
                'heartbeatMs': 20000,
                'pendingInteractions': <Object>[],
              }));
            }
          }
        });
      });

      final transport = GbridgeHttpTransport(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          pairCode: 'PAIR-ACTIVE-999',
        ),
      );
      final stream = GbridgeStreamClient(transport, autoReconnect: false);
      addTearDown(() async {
        await stream.dispose();
        transport.close(force: true);
      });

      // Start connect #1, wait until hello is sent, then supersede it via disconnect() before welcome!
      final firstConnect = stream.connect();
      firstConnect.ignore();
      await firstWsConnected.future;
      expect(hellos.first['toolOutputCoalesceMs'], 100);
      expect(hellos.first['pairCode'], 'PAIR-ACTIVE-999');

      // Disconnect advances _connEpoch; releasing the stale welcome must NOT clear activePairCode!
      await stream.disconnect();
      releaseFirstWelcome.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(
        transport.activePairCode,
        'PAIR-ACTIVE-999',
        reason: 'superseded handshake must not wipe active pairCode',
      );

      // Fresh connect #2 completes on the current epoch -> NOW pairCode IS cleared!
      final info = await stream.connect();
      expect(info.bootId, 'boot-epoch-2');
      expect(transport.activePairCode, isNull);
    });
  });

  group('TurnStreamReducer StringBuffer tool output accumulation', () {
    test('reduces 500 tool.output frames rapidly with zero dropped characters and settles cleanly', () {
      final reducer = TurnStreamReducer();
      reducer.apply(const StreamFrame(
        op: 'event',
        seq: 1,
        type: 'turn.start',
        data: {'turnId': 'turn-1', 'eventSeq': 1},
      ));
      reducer.apply(const StreamFrame(
        op: 'event',
        seq: 2,
        type: 'tool.call',
        data: {'turnId': 'turn-1', 'callId': 'call-bash-1', 'name': 'bash', 'title': 'Run build', 'eventSeq': 2},
      ));

      final expected = StringBuffer();
      final sw = Stopwatch()..start();
      for (var i = 0; i < 500; i++) {
        final line = '[chunk-$i] compiling module_${i % 32}.dart :: ok\n';
        expected.write(line);
        final changed = reducer.apply(StreamFrame(
          op: 'delta',
          seq: 3 + i,
          type: i.isEven ? 'tool.output' : 'tool.delta',
          data: {
            'turnId': 'turn-1',
            'callId': 'call-bash-1',
            'name': 'bash',
            if (i.isEven) 'chunk': line else 'delta': line,
            'eventSeq': 3 + i,
          },
        ));
        expect(changed, isTrue);
      }
      sw.stop();

      // Zero-flush check while buffered
      expect(reducer.activeTurnHasOutput, isTrue);
      // Materialize via .turns
      final midTool = reducer.turns.single.steps.whereType<ToolStep>().single;
      expect(midTool.callId, 'call-bash-1');
      expect(midTool.status, 'running');
      expect(midTool.hasFullOutput, isTrue);
      expect(midTool.summary, expected.toString());
      expect(sw.elapsedMilliseconds, lessThan(1000), reason: '500 tool output frames should reduce in O(L) time');

      // Append a coalesced `chunks` batch and settle via `tool.result` (without overriding summary)
      const finalChunk = 'BUILD SUCCEEDED\n';
      expected.write(finalChunk);
      reducer.apply(const StreamFrame(
        op: 'delta',
        seq: 600,
        type: 'turn.delta',
        data: {
          'turnId': 'turn-1',
          'eventSeq': 600,
          'chunk': {'type': 'tool-output', 'callId': 'call-bash-1', 'name': 'bash', 'text': finalChunk},
        },
      ));
      reducer.apply(const StreamFrame(
        op: 'event',
        seq: 601,
        type: 'tool.result',
        data: {'turnId': 'turn-1', 'callId': 'call-bash-1', 'status': 'ok', 'eventSeq': 601},
      ));

      final settledTool = reducer.turns.single.steps.whereType<ToolStep>().single;
      expect(settledTool.status, 'ok');
      expect(settledTool.summary, expected.toString());
    });
  });

  group('Checkpoint Diff & Partial Restore SDK models and client methods', () {
    test('WorkspaceCheckpointDiffResult & Capabilities models serialize/deserialize cleanly', () {
      final caps = Capabilities.fromJson({
        'v': 1,
        'bridgeVersion': '0.2.11',
        'dshVersion': '0.3.0',
        'bootId': 'boot-1',
        'host': {'name': 'mac', 'platform': 'darwin', 'arch': 'arm64', 'isLocalAndroid': false},
        'transport': {
          'wsPath': '/gbridge/v1/stream',
          'coalesceMs': 16,
          'toolOutputCoalesceMs': 100,
          'replayCapacity': 2000,
        },
        'capabilities': {
          'toolOutputCoalesceMs': 100,
          'checkpointDiff': true,
          'checkpointPartialRestore': true,
        },
        'domains': {
          'files': {
            'ok': true,
            'features': ['checkpoints', 'checkpointDiff', 'checkpointPartialRestore'],
          },
        },
      });
      expect(caps.transport.toolOutputCoalesceMs, 100);
      expect(caps.toolOutputCoalesceMs, 100);
      expect(caps.supportsCheckpointDiff, isTrue);
      expect(caps.supportsCheckpointPartialRestore, isTrue);

      final diffModel = WorkspaceCheckpointDiffResult.fromJson({
        'checkpointId': 'ckpt-42',
        'truncated': true,
        'totalAdditions': 5,
        'totalDeletions': 2,
        'diff': 'diff --git a/a.dart b/a.dart\n+ok',
        'files': [
          {
            'path': 'a.dart',
            'status': 'modified',
            'additions': 5,
            'deletions': 2,
            'binary': false,
            'truncated': true,
            'diff': 'diff --git a/a.dart b/a.dart\n+ok',
          },
        ],
      });
      expect(diffModel.checkpointId, 'ckpt-42');
      expect(diffModel.truncated, isTrue);
      expect(diffModel.files.single.path, 'a.dart');
      expect(diffModel.files.single.additions, 5);
      expect(diffModel.files.single.deletions, 2);
      final roundTrip = WorkspaceCheckpointDiffResult.fromJson(diffModel.toJson());
      expect(roundTrip.checkpointId, diffModel.checkpointId);
      expect(roundTrip.files.single.diff, diffModel.files.single.diff);
    });

    test('GbridgeClient.getWorkspaceCheckpointDiff and restoreWorkspaceCheckpoint serialize paths properly', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final capturedBodies = <Map<String, dynamic>>[];
      String? diffRequestPath;
      String? diffSessionQuery;

      server.listen((req) async {
        if (req.method == 'GET' && req.uri.path.endsWith('/diff')) {
          diffRequestPath = req.uri.path;
          diffSessionQuery = req.uri.queryParameters['sessionId'];
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'v': 1,
            'checkpointId': 'ckpt-99',
            'truncated': false,
            'totalAdditions': 3,
            'totalDeletions': 1,
            'diff': 'diff --git a/lib/main.dart b/lib/main.dart\n+hello',
            'files': [
              {
                'path': 'lib/main.dart',
                'status': 'modified',
                'additions': 3,
                'deletions': 1,
                'binary': false,
                'truncated': false,
                'diff': 'diff --git a/lib/main.dart b/lib/main.dart\n+hello',
              },
            ],
          }));
          await req.response.close();
          return;
        }
        if (req.method == 'POST' && req.uri.path.endsWith('/checkpoints/restore')) {
          final bodyText = await utf8.decoder.bind(req).join();
          final body = jsonDecode(bodyText) as Map<String, dynamic>;
          capturedBodies.add(body);
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'v': 1,
            'restored': true,
            'partial': body.containsKey('paths'),
            'restoredPaths': body['paths'] ?? ['lib/main.dart'],
            'backupCheckpointId': 'ckpt-backup-1',
          }));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
      );
      addTearDown(() => client.dispose());

      final diff = await client.getWorkspaceCheckpointDiff('ws-alpha', 'ckpt-99', sessionId: 'sess-1');
      expect(diffRequestPath, '/gbridge/v1/workspaces/ws-alpha/checkpoints/ckpt-99/diff');
      expect(diffSessionQuery, 'sess-1');
      expect(diff.checkpointId, 'ckpt-99');
      expect(diff.files.single.path, 'lib/main.dart');
      expect(diff.totalAdditions, 3);
      expect(diff.totalDeletions, 1);

      // Partial restore sends `paths`
      final partial = await client.restoreWorkspaceCheckpoint(
        'ws-alpha',
        checkpointId: 'ckpt-99',
        paths: ['lib/main.dart', 'README.md'],
      );
      expect(partial['partial'], isTrue);
      expect(partial['backupCheckpointId'], 'ckpt-backup-1');
      expect(capturedBodies.first['id'], 'ckpt-99');
      expect(capturedBodies.first['paths'], ['lib/main.dart', 'README.md']);

      // Legacy full restore omits `paths` completely
      await client.restoreWorkspaceCheckpoint('ws-alpha', checkpointId: 'ckpt-99');
      expect(capturedBodies[1].containsKey('paths'), isFalse);
    });
  });

  group('GbridgeHttpTransport loopback proxy bypass & SSE redirect hardening', () {
    test('probeDshSseVersion does not follow 302 redirects and returns null', () async {
      final sseTargetServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final redirectServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await sseTargetServer.close(force: true);
        await redirectServer.close(force: true);
      });

      var targetHits = 0;
      sseTargetServer.listen((req) async {
        targetHits++;
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
        req.response.write('data: {"graph":{"release":{"version":"2.4.6"}}}\n\n');
        await req.response.close();
      });

      var redirectHits = 0;
      redirectServer.listen((req) async {
        redirectHits++;
        req.response.statusCode = HttpStatus.found;
        req.response.headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:${sseTargetServer.port}/plugins/events',
        );
        req.response.write('redirecting to another sse endpoint');
        await req.response.close();
      });

      final redirectTransport = GbridgeHttpTransport(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${redirectServer.port}')),
      );
      addTearDown(() => redirectTransport.close(force: true));

      final probed = await redirectTransport.probeDshSseVersion(timeout: const Duration(seconds: 2));
      expect(probed, isNull);
      expect(redirectHits, 1);
      expect(targetHits, 0, reason: 'probeDshSseVersion must not follow 3xx redirects');

      // Sanity check: the target SSE endpoint itself returns the version when probed directly.
      final directTransport = GbridgeHttpTransport(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${sseTargetServer.port}')),
      );
      addTearDown(() => directTransport.close(force: true));

      final directVersion = await directTransport.probeDshSseVersion(timeout: const Duration(seconds: 2));
      expect(directVersion, '2.4.6');
      expect(targetHits, 1);
    });

    test('loopback HostEndpoint routes DIRECT bypassing external proxy while remote hosts still use proxy', () async {
      final targetServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final proxyServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await targetServer.close(force: true);
        await proxyServer.close(force: true);
      });

      var targetHits = 0;
      String? targetAuth;
      String? targetCookie;
      targetServer.listen((req) async {
        targetHits++;
        targetAuth = req.headers.value(HttpHeaders.authorizationHeader);
        targetCookie = req.headers.value(HttpHeaders.cookieHeader);
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write('{"via":"direct"}');
        await req.response.close();
      });

      var proxyHits = 0;
      final proxySeenHosts = <String>[];
      proxyServer.listen((req) async {
        proxyHits++;
        proxySeenHosts.add(req.headers.host ?? '');
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write('{"via":"proxy"}');
        await req.response.close();
      });

      final proxyLookupHosts = <String>[];

      await HttpOverrides.runZoned(
        () async {
          // 1. Live loopback request with Bearer token & dsh-auth cookie goes DIRECT and never hits proxy.
          final loopbackTransport = GbridgeHttpTransport(
            HostEndpoint.http(
              baseUri: Uri.parse('http://127.0.0.1:${targetServer.port}'),
              token: 'tok-loopback-secret',
              cookie: 'dsh-auth-v1=cookie-loopback-secret',
            ),
          );
          addTearDown(() => loopbackTransport.close(force: true));

          final loopbackRes = await loopbackTransport.requestJson('GET', '/gbridge/v1/ping');
          expect(loopbackRes['via'], 'direct');
          expect(targetHits, 1);
          expect(targetAuth, 'Bearer tok-loopback-secret');
          expect(targetCookie, 'dsh-auth-v1=cookie-loopback-secret');
          expect(proxyHits, 0, reason: 'loopback HostEndpoint must bypass external proxy');
          expect(proxyLookupHosts, isEmpty, reason: 'DIRECT client must not query env proxy for 127.0.0.1');

          // 2. Additional loopback forms (localhost, *.localhost, 127.0.0.0/8, 0.0.0.0, ::1, ::ffff:127.x.x.x,
          //    case & trailing dot) must also bypass proxy lookup completely.
          for (final loopbackUri in [
            'http://localhost:${targetServer.port}',
            'http://LOCALHOST.:${targetServer.port}',
            'http://sub.localhost:1',
            'http://127.0.0.2:1',
            'http://0.0.0.0:1',
            'http://[::1]:1',
            'http://[::ffff:127.0.0.1]:1',
          ]) {
            final t = GbridgeHttpTransport(
              HostEndpoint.http(
                baseUri: Uri.parse(loopbackUri),
                token: 'tok-loopback-secret',
                cookie: 'dsh-auth-v1=cookie-loopback-secret',
              ),
              timeout: const Duration(milliseconds: 400),
            );
            try {
              await t.requestJson('GET', '/gbridge/v1/ping');
            } catch (_) {
              // Unbound loopback ports / unresolvable *.localhost are expected to fail directly, never via proxy.
            } finally {
              t.close(force: true);
            }
          }
          expect(proxyHits, 0, reason: 'no loopback variant may leak credentials to external proxy');
          expect(proxyLookupHosts, isEmpty, reason: 'no loopback variant may invoke findProxyFromEnvironment');

          // 3. Non-loopback remote hosts remain unaffected and continue using the configured proxy.
          for (final remoteUri in const [
            'http://remote.example.test:8080',
            'http://localhost.example.com:8080',
            'http://192.168.1.10:8080',
            'http://[::ffff:192.168.1.10]:8080',
          ]) {
            final remoteTransport = GbridgeHttpTransport(
              HostEndpoint.http(baseUri: Uri.parse(remoteUri)),
            );
            try {
              final remoteRes = await remoteTransport.requestJson('GET', '/gbridge/v1/ping');
              expect(remoteRes['via'], 'proxy', reason: 'expected $remoteUri to route via proxy');
            } finally {
              remoteTransport.close(force: true);
            }
          }
          expect(proxyHits, 4);
          expect(proxyLookupHosts.length, greaterThanOrEqualTo(4));
          expect(proxySeenHosts, contains('remote.example.test'));
          expect(proxySeenHosts, contains('localhost.example.com'));
        },
        findProxyFromEnvironment: (uri, _) {
          proxyLookupHosts.add(uri.host);
          return 'PROXY 127.0.0.1:${proxyServer.port}';
        },
      );
    });
  });
}
