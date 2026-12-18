import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

class _FixedRandom implements math.Random {
  _FixedRandom(this.value);
  final double value;

  @override
  bool nextBool() => value >= 0.5;

  @override
  double nextDouble() => value;

  @override
  int nextInt(int max) => (value * max).floor().clamp(0, max - 1);
}

class _FakeTimer implements Timer {
  _FakeTimer(this._onCancel);

  final void Function() _onCancel;
  bool _active = true;

  @override
  void cancel() {
    if (!_active) return;
    _active = false;
    _onCancel();
  }

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

class _FakeMuxSocket implements GbridgeRawWebSocket {
  _FakeMuxSocket({required this.onSend});

  final void Function(String raw, StreamController<String> controller) onSend;
  final _messages = StreamController<String>.broadcast();
  final _done = Completer<void>();

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<void> get done => _done.future;

  @override
  void sendText(String text) {
    onSend(text, _messages);
  }

  void simulateServerClose() {
    if (!_messages.isClosed) {
      unawaited(_messages.close());
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    simulateServerClose();
  }
}

void main() {
  group('ReconnectBackoff decorrelated jitter & reset', () {
    test('enforces 500ms floor, 30s cap, deterministic RNG, and immediate reset', () {
      final minBackoff = ReconnectBackoff(random: _FixedRandom(0.0));
      expect(minBackoff.attempt, 0);
      expect(minBackoff.nextDelay(), const Duration(milliseconds: 500));
      expect(minBackoff.nextDelay(), const Duration(milliseconds: 500));
      expect(minBackoff.attempt, 2);

      final maxBackoff = ReconnectBackoff(random: _FixedRandom(1.0));
      expect(maxBackoff.nextDelay(), const Duration(milliseconds: 1500));
      expect(maxBackoff.nextDelay(), const Duration(milliseconds: 4500));
      expect(maxBackoff.nextDelay(), const Duration(milliseconds: 13500));
      expect(maxBackoff.nextDelay(), const Duration(seconds: 30));
      expect(maxBackoff.nextDelay(), const Duration(seconds: 30));

      // Reset immediately brings attempt & ladder back to 500ms baseline
      maxBackoff.reset();
      expect(maxBackoff.attempt, 0);
      expect(maxBackoff.lastDelay, const Duration(milliseconds: 500));
      expect(maxBackoff.nextDelay(), const Duration(milliseconds: 1500));

      // Reproducibility & decorrelated spread across distinct seeds
      final seededA1 = ReconnectBackoff(random: math.Random(42));
      final seededA2 = ReconnectBackoff(random: math.Random(42));
      final seededB = ReconnectBackoff(random: math.Random(999));

      final seqA1 = [for (var i = 0; i < 14; i++) seededA1.nextDelay().inMilliseconds];
      final seqA2 = [for (var i = 0; i < 14; i++) seededA2.nextDelay().inMilliseconds];
      final seqB = [for (var i = 0; i < 14; i++) seededB.nextDelay().inMilliseconds];

      expect(seqA1, equals(seqA2));
      expect(seqA1, isNot(equals(seqB)));
      for (final d in [...seqA1, ...seqB]) {
        expect(d, inInclusiveRange(500, 30000));
      }
      // Attempts >= 10 enter bounded slow-poll [24000, 30000]
      for (var i = 10; i < 14; i++) {
        expect(seqA1[i], inInclusiveRange(24000, 30000));
        expect(seqB[i], inInclusiveRange(24000, 30000));
      }
    });

    test('GbridgeStreamClient uses injected reconnectRandom and resets backoff immediately on welcome', () async {
      var acceptConnections = false;
      WebSocket? serverWs;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        try {
          await serverWs?.close();
        } catch (_) {}
        await server.close(force: true);
      });

      server.listen((req) async {
        if (!acceptConnections || !WebSocketTransformer.isUpgradeRequest(req)) {
          req.response.statusCode = 503;
          await req.response.close();
          return;
        }
        final ws = await WebSocketTransformer.upgrade(req);
        serverWs = ws;
        ws.listen((raw) {
          if (raw is! String) return;
          final msg = jsonDecode(raw) as Map<String, dynamic>;
          if (msg['op'] == 'hello') {
            ws.add(jsonEncode({
              'op': 'welcome',
              'v': 1,
              'bootId': 'boot-backoff-reset',
              'currentSeq': 1,
              'resumed': false,
              'replayedCount': 0,
              'heartbeatMs': 20000,
              'pendingInteractions': <Object>[],
            }));
          }
        });
      });

      const seed = 202604;
      final reference = ReconnectBackoff(random: math.Random(seed));
      final expectedFirst3 = [
        reference.nextDelay().inMilliseconds,
        reference.nextDelay().inMilliseconds,
        reference.nextDelay().inMilliseconds,
      ];
      reference.reset();
      final expectedAfterReset = reference.nextDelay().inMilliseconds;

      final transport = GbridgeHttpTransport(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
      );
      final stream = GbridgeStreamClient(
        transport,
        autoReconnect: true,
        reconnectRandom: math.Random(seed),
      );
      addTearDown(() async {
        await stream.dispose();
        transport.close(force: true);
      });

      final recordedDelays = <int>[];
      final pendingTimers = <({Duration duration, void Function() callback})>[];

      await runZoned(
        () async {
          // 1) Initial connect fails -> schedules reconnect #1
          await expectLater(stream.connect(), throwsA(anything));
          expect(stream.reconnectAttempt, 1);

          // 2) Drive 2 more failing reconnects (total 3 scheduled delays)
          for (var i = 0; i < 2; i++) {
            expect(pendingTimers, isNotEmpty);
            final t = pendingTimers.removeAt(0);
            recordedDelays.add(t.duration.inMilliseconds);
            t.callback();
            await Future<void>.delayed(const Duration(milliseconds: 40));
          }
          expect(pendingTimers, isNotEmpty);
          final thirdTimer = pendingTimers.removeAt(0);
          recordedDelays.add(thirdTimer.duration.inMilliseconds);
          expect(recordedDelays, equals(expectedFirst3));
          expect(stream.reconnectAttempt, 3);

          // 3) Bring server up and run the 3rd timer -> welcome resets backoff to 0!
          acceptConnections = true;
          final welcomeFuture = stream.welcomes.first;
          thirdTimer.callback();
          final welcome = await welcomeFuture.timeout(const Duration(seconds: 3));
          expect(welcome.bootId, 'boot-backoff-reset');
          expect(stream.reconnectAttempt, 0);

          // 4) Drop server socket -> next reconnect starts fresh from attempt 0!
          acceptConnections = false;
          await serverWs?.close(WebSocketStatus.goingAway, 'restart');
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(pendingTimers, isNotEmpty);
          expect(pendingTimers.first.duration.inMilliseconds, equals(expectedAfterReset));
          expect(stream.reconnectAttempt, 1);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, f) {
            if (duration.inMilliseconds >= 400 && duration.inMilliseconds <= 35000) {
              final entry = (duration: duration, callback: f);
              pendingTimers.add(entry);
              return _FakeTimer(() => pendingTimers.remove(entry));
            }
            return parent.createTimer(zone, duration, f);
          },
        ),
      );
    });

    test('VanillaDshMuxEngine uses injected reconnectRandom and resets backoff on ready handshake', () async {
      const seed = 7711;
      final reference = ReconnectBackoff(random: math.Random(seed));
      final expectedDelays = [
        reference.nextDelay().inMilliseconds,
        reference.nextDelay().inMilliseconds,
      ];
      reference.reset();
      final expectedPostReset = reference.nextDelay().inMilliseconds;

      var failOpens = true;
      _FakeMuxSocket? activeSocket;
      final engine = VanillaDshMuxEngine(
        normalizer: VanillaDshNormalizer(),
        autoReconnect: true,
        reconnectRandom: math.Random(seed),
        openSocket: (_) async {
          if (failOpens) {
            throw const GbridgeException(
              status: 503,
              code: 'gbridge/ws_unavailable',
              message: 'down',
            );
          }
          final sock = _FakeMuxSocket(
            onSend: (raw, controller) {
              final msg = jsonDecode(raw) as Map<String, dynamic>;
              if (msg['type'] == 'open' && msg['endpoint'] == r'$events') {
                scheduleMicrotask(() {
                  if (!controller.isClosed) {
                    controller.add(jsonEncode({
                      'type': 'item',
                      'streamId': msg['streamId'],
                      'value': {'type': 'ready', 'clientId': 'mux-1'},
                    }));
                  }
                });
              }
            },
          );
          activeSocket = sock;
          return sock;
        },
      );
      addTearDown(engine.dispose);

      final recordedDelays = <int>[];
      final pendingTimers = <({Duration duration, void Function() callback})>[];

      await runZoned(
        () async {
          await expectLater(engine.connect(), throwsA(isA<GbridgeException>()));
          expect(pendingTimers, isNotEmpty);
          final t1 = pendingTimers.removeAt(0);
          recordedDelays.add(t1.duration.inMilliseconds);
          t1.callback();
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);

          expect(pendingTimers, isNotEmpty);
          final t2 = pendingTimers.removeAt(0);
          recordedDelays.add(t2.duration.inMilliseconds);
          expect(recordedDelays, equals(expectedDelays));
          expect(engine.reconnectAttempt, 2);

          // Heal on next reconnect -> backoff immediately resets to 0
          failOpens = false;
          final welcomeFut = engine.welcomes.first;
          t2.callback();
          await welcomeFut.timeout(const Duration(seconds: 2));
          expect(engine.reconnectAttempt, 0);

          // Disconnect -> restarts from attempt 0
          failOpens = true;
          activeSocket?.simulateServerClose();
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);
          expect(pendingTimers, isNotEmpty);
          expect(pendingTimers.first.duration.inMilliseconds, equals(expectedPostReset));
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, f) {
            if (duration.inMilliseconds >= 400 && duration.inMilliseconds <= 35000 && duration.inMilliseconds != 1800) {
              final entry = (duration: duration, callback: f);
              pendingTimers.add(entry);
              return _FakeTimer(() => pendingTimers.remove(entry));
            }
            return parent.createTimer(zone, duration, f);
          },
        ),
      );
    });
  });

  group('cancelSignal propagation for searchWorkspaceFiles, getWorkspaceCheckpointDiff & requestJsonCancellable', () {
    test('searchWorkspaceFiles aborts hanging request immediately on cancelSignal and supports rapid-typing superseding',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final hitQueries = <String>[];
      final firstRequestArrived = Completer<void>();

      server.listen((req) async {
        final q = req.uri.queryParameters['q'] ?? '';
        hitQueries.add(q);
        if (q == 'hang' || q == 'a' || q == 'ab') {
          if (q == 'hang' && !firstRequestArrived.isCompleted) {
            firstRequestArrived.complete();
          }
          // Hold response open until client aborts or long timeout expires.
          await Future<void>.delayed(const Duration(seconds: 8));
          try {
            req.response.statusCode = 200;
            req.response.write('{"v":1,"ok":true,"query":"$q","engine":"node","truncated":false,"durationMs":8000,"totalMatches":0,"matches":[]}');
            await req.response.close();
          } catch (_) {}
          return;
        }
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'v': 1,
          'ok': true,
          'query': q,
          'engine': 'rg',
          'truncated': false,
          'durationMs': 3,
          'totalMatches': 1,
          'matches': [
            {
              'path': 'lib/main.dart',
              'line': 10,
              'column': 1,
              'text': 'final x = "$q";',
              'submatches': [
                {'start': 11, 'end': 11 + q.length, 'match': q},
              ],
            },
          ],
        }));
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        timeout: const Duration(seconds: 10),
      );
      addTearDown(client.dispose);

      // 1) Hanging search cancelled mid-flight fails immediately (< 500ms vs 10s timeout)
      final cancelHang = Completer<void>();
      final sw = Stopwatch()..start();
      final hangFuture = client.searchWorkspaceFiles(
        'ws-1',
        query: 'hang',
        cancelSignal: cancelHang.future,
      );
      await firstRequestArrived.future.timeout(const Duration(seconds: 2));
      cancelHang.complete();
      await expectLater(
        hangFuture,
        throwsA(isA<GbridgeException>()
            .having((e) => e.code, 'code', 'gbridge/cancelled')
            .having((e) => e.isCancelled, 'isCancelled', isTrue)),
      );
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(1000));

      // 2) Rapid typing: cancel 'a' & 'ab', keep 'abc' -> only 'abc' succeeds!
      final c1 = Completer<void>();
      final c2 = Completer<void>();
      final f1 = client.searchWorkspaceFiles('ws-1', query: 'a', cancelSignal: c1.future);
      c1.complete();
      final f2 = client.searchWorkspaceFiles('ws-1', query: 'ab', cancelSignal: c2.future);
      c2.complete();
      final f3 = client.searchWorkspaceFiles('ws-1', query: 'abc');

      await expectLater(
        f1,
        throwsA(isA<GbridgeException>().having((e) => e.isCancelled, 'isCancelled', isTrue)),
      );
      await expectLater(
        f2,
        throwsA(isA<GbridgeException>().having((e) => e.isCancelled, 'isCancelled', isTrue)),
      );
      final finalRes = await f3;
      expect(finalRes.query, 'abc');
      expect(finalRes.totalMatches, 1);
      expect(finalRes.matches.single.path, 'lib/main.dart');
    });

    test('getWorkspaceCheckpointDiff & getCheckpointDiff abort immediately on cancelSignal (headers, mid-body, and 503 retry)',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final diffArrived = Completer<void>();
      final bodyChunkSent = Completer<void>();
      var retryCount = 0;

      server.listen((req) async {
        if (req.uri.path.contains('ckpt-hang')) {
          if (!diffArrived.isCompleted) diffArrived.complete();
          await Future<void>.delayed(const Duration(seconds: 8));
          try {
            req.response.statusCode = 200;
            await req.response.close();
          } catch (_) {}
          return;
        }
        if (req.uri.path.contains('ckpt-slow-body')) {
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          try {
            req.response.add(utf8.encode('{"v":1,"checkpointId":"ckpt-slow-body","diff":"'));
            await req.response.flush();
            if (!bodyChunkSent.isCompleted) bodyChunkSent.complete();
            await Future<void>.delayed(const Duration(seconds: 8));
            req.response.add(utf8.encode('"}'));
            await req.response.close();
          } catch (_) {}
          return;
        }
        if (req.uri.path.contains('ckpt-503')) {
          retryCount++;
          req.response.statusCode = 503;
          req.response.headers.contentType = ContentType.json;
          req.response.write('{"error":{"code":"gbridge/reloading","message":"reloading"}}');
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        timeout: const Duration(seconds: 10),
      );
      addTearDown(client.dispose);

      // 1) Cancel while awaiting response headers via getCheckpointDiff alias
      final cancelHeaders = Completer<void>();
      final sw1 = Stopwatch()..start();
      final diffFuture = client.getCheckpointDiff(
        'ws-1',
        'ckpt-hang',
        cancelSignal: cancelHeaders.future,
      );
      await diffArrived.future.timeout(const Duration(seconds: 2));
      cancelHeaders.complete();
      await expectLater(
        diffFuture,
        throwsA(isA<GbridgeException>()
            .having((e) => e.code, 'code', 'gbridge/cancelled')
            .having((e) => e.isCancelled, 'isCancelled', isTrue)),
      );
      sw1.stop();
      expect(sw1.elapsedMilliseconds, lessThan(1000));

      // 2) Cancel mid-body streaming via getWorkspaceCheckpointDiff
      final cancelBody = Completer<void>();
      final bodyFuture = client.getWorkspaceCheckpointDiff(
        'ws-1',
        'ckpt-slow-body',
        cancelSignal: cancelBody.future,
      );
      await bodyChunkSent.future.timeout(const Duration(seconds: 2));
      cancelBody.complete();
      await expectLater(
        bodyFuture,
        throwsA(isA<GbridgeException>().having((e) => e.isCancelled, 'isCancelled', isTrue)),
      );

      // 3) Cancel during 503 reload retry backoff stops further retries immediately
      final cancelRetry = Completer<void>();
      final retryFuture = client.getWorkspaceCheckpointDiff(
        'ws-1',
        'ckpt-503',
        cancelSignal: cancelRetry.future,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      cancelRetry.complete();
      await expectLater(
        retryFuture,
        throwsA(isA<GbridgeException>().having((e) => e.isCancelled, 'isCancelled', isTrue)),
      );
      final hitsAtCancel = retryCount;
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(retryCount, equals(hitsAtCancel), reason: 'cancelled request must not keep retrying 503');
    });
  });
}
