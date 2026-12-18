import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  test('only an authoritative pre-dispatch reload can retry a message POST', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final transport = GbridgeHttpTransport(HostEndpoint.http(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
    ));
    addTearDown(transport.close);
    final seen = <String>[];
    server.listen((req) async {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      final id = body['clientRequestId'] as String;
      seen.add(id);
      final reject = id == 'preflight' && seen.where((v) => v == id).length == 1;
      req.response.headers.contentType = ContentType.json;
      if (reject || id == 'ambiguous') {
        req.response.statusCode = 503;
        req.response.write(jsonEncode({'error': {
          'code': reject ? 'gbridge/reloading' : 'gbridge/upstream_error',
          'message': 'diagnostics mention gbridge/reloading',
        }}));
      } else {
        req.response.write('{"v":1,"result":{"accepted":true}}');
      }
      await req.response.close();
    });
    Future<Map<String, dynamic>> send(String id) => transport.requestJson(
      'POST', '/gbridge/v1/sessions/demo/messages',
      body: {'text': '合成测试', 'clientRequestId': id},
    );
    await expectLater(send('ambiguous'), throwsA(isA<GbridgeException>()));
    expect(seen, ['ambiguous']);
    expect((await send('preflight'))['result']['accepted'], true);
    expect(seen, ['ambiguous', 'preflight', 'preflight']);
  });

  test('WS 503 during reload never misclassifies as needsAuth and never calls auth exchange (even with 401 in path)',
      () async {
    var authCalls = 0;
    var wsAttempts = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      if (req.uri.path == '/api/auth/token') {
        authCalls++;
        req.response.statusCode = HttpStatus.unauthorized;
        await req.response.close();
        return;
      }
      if (req.uri.path.contains('/stream')) {
        wsAttempts++;
        if (wsAttempts == 1) {
          req.response.statusCode = HttpStatus.serviceUnavailable;
          req.response.headers.set('retry-after', '1');
          req.response.write('gbridge/reloading');
          await req.response.close();
          return;
        }
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((raw) {
          final msg = jsonDecode(raw as String) as Map<String, dynamic>;
          if (msg['op'] == 'hello') {
            ws.add(jsonEncode({
              'op': 'welcome',
              'v': 1,
              'bootId': 'boot-503-ok',
              'latestSeq': 0,
              'resumed': false,
              'pendingInteractions': const <Object>[],
            }));
          }
        });
        return;
      }
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    });

    final transport = GbridgeHttpTransport(
      HostEndpoint.http(
        baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
        token: 'tok-401-safe',
      ),
    );
    final stream = GbridgeStreamClient(
      transport,
      wsPath: '/gbridge/v1/stream?tag=4010',
      autoReconnect: true,
    );
    addTearDown(() async {
      await stream.dispose();
      transport.close();
    });

    final phases = <ConnectionPhase>[];
    final sub = stream.phases.listen(phases.add);
    addTearDown(sub.cancel);

    await expectLater(stream.connect(), throwsA(isA<WebSocketException>()));
    expect(phases, isNot(contains(ConnectionPhase.needsAuth)));
    expect(stream.phase, ConnectionPhase.reconnecting);
    expect(authCalls, 0);

    // Trigger immediate recovery on attempt #2
    stream.reconnectNow();
    final welcome = await stream.welcomes.first.timeout(const Duration(seconds: 3));
    expect(welcome.bootId, 'boot-503-ok');
    expect(stream.phase, ConnectionPhase.connected);
    expect(stream.lastWelcome?.bootId, 'boot-503-ok');
    expect(authCalls, 0);
  });

  test('idempotent GET transparently retries once on a closed keep-alive socket', () async {
    var acceptCount = 0;
    final rawServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(rawServer.close);

    rawServer.listen((socket) {
      acceptCount++;
      final attempt = acceptCount;
      socket.listen((_) {
        if (attempt == 1) {
          // Abruptly drop socket before writing headers (simulates stale Node keep-alive race)
          socket.destroy();
          return;
        }
        const body = '{"ok":true,"attempt":2}';
        socket.write(
          'HTTP/1.1 200 OK\r\n'
          'Content-Type: application/json\r\n'
          'Content-Length: ${body.length}\r\n'
          'Connection: close\r\n'
          '\r\n'
          '$body',
        );
        socket.close();
      });
    });

    final transport = GbridgeHttpTransport(
      HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${rawServer.port}')),
    );
    addTearDown(transport.close);

    final res = await transport.requestJson('GET', '/gbridge/v1/healthz');
    expect(res['ok'], isTrue);
    expect(res['attempt'], 2);
    expect(acceptCount, 2);
  });

  test('checkLiveness(force: true) requires matching pong id and ignores unrelated frames', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    var respondWithMatchingPong = true;
    server.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((raw) {
        final msg = jsonDecode(raw as String) as Map<String, dynamic>;
        if (msg['op'] == 'hello') {
          ws.add(jsonEncode({
            'op': 'welcome',
            'v': 1,
            'bootId': 'boot-liveness',
            'latestSeq': 1,
            'resumed': false,
            'pendingInteractions': const <Object>[],
          }));
        } else if (msg['op'] == 'ping') {
          // Send unrelated noise frame first (must NOT satisfy forced liveness!)
          ws.add(jsonEncode({
            'op': 'event',
            'seq': 2,
            'channel': 'host',
            'type': 'noop',
            'data': const <String, Object?>{},
          }));
          if (respondWithMatchingPong) {
            // Wrong-id pong must also be ignored until matching id arrives
            ws.add(jsonEncode({'op': 'pong', 'id': 'wrong-id'}));
            ws.add(jsonEncode({'op': 'pong', 'id': msg['id']}));
          }
        }
      });
    });

    final transport = GbridgeHttpTransport(
      HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
    );
    final stream = GbridgeStreamClient(
      transport,
      autoReconnect: false,
    );
    addTearDown(() async {
      await stream.dispose();
      transport.close();
    });

    await stream.connect();
    expect(
      await stream.checkLiveness(
        timeout: const Duration(milliseconds: 600),
        force: true,
      ),
      isTrue,
    );

    // Now withhold matching pong (only unrelated event arrives) -> MUST time out false!
    respondWithMatchingPong = false;
    expect(
      await stream.checkLiveness(
        timeout: const Duration(milliseconds: 350),
        force: true,
      ),
      isFalse,
    );
  });

  test('reconnectNow() during an aborting connect retries promptly instead of sleeping in backoff', () async {
    var attempts = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      attempts++;
      if (attempts == 1) {
        // Hold first upgrade open slightly, then reject with 503
        await Future<void>.delayed(const Duration(milliseconds: 120));
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((raw) {
        final msg = jsonDecode(raw as String) as Map<String, dynamic>;
        if (msg['op'] == 'hello') {
          ws.add(jsonEncode({
            'op': 'welcome',
            'v': 1,
            'bootId': 'boot-fast-retry',
            'latestSeq': 0,
            'resumed': false,
            'pendingInteractions': const <Object>[],
          }));
        }
      });
    });

    final transport = GbridgeHttpTransport(
      HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
    );
    final stream = GbridgeStreamClient(
      transport,
      autoReconnect: true,
    );
    addTearDown(() async {
      await stream.dispose();
      transport.close();
    });

    final firstConnect = stream.connect().then<void>((_) {}, onError: (_) {});
    await Future<void>.delayed(const Duration(milliseconds: 40));
    final sw = Stopwatch()..start();
    // Called while attempt #1 is STILL in flight — must set `_pendingImmediateReconnect`
    stream.reconnectNow();
    await firstConnect;
    final welcome = await stream.welcomes.first.timeout(const Duration(seconds: 2));
    sw.stop();

    expect(welcome.bootId, 'boot-fast-retry');
    expect(attempts, greaterThanOrEqualTo(2));
    expect(sw.elapsedMilliseconds, lessThan(1500));
  });

  test('VanillaDshMuxEngine reopens \$events when \$events closes during initial handshake and resetConnectionPool invalidates adapter cache',
      () async {
    var eventsConnections = 0;
    var workspacesHits = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      if (req.uri.path == '/api/remote.mux' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((raw) {
          if (raw is! String) return;
          final msg = jsonDecode(raw) as Map<String, dynamic>;
          final type = msg['type']?.toString();
          final sid = msg['streamId']?.toString() ?? '';
          if (type == 'open') {
            final ep = msg['endpoint']?.toString() ?? '';
            if (ep == r'$events') {
              eventsConnections++;
              if (eventsConnections == 1) {
                // Close $events right during initial handshake before `ready`!
                ws.add(jsonEncode({'type': 'end', 'streamId': sid}));
                return;
              }
              ws.add(jsonEncode({
                'type': 'item',
                'streamId': sid,
                'value': {
                  'type': 'ready',
                  'clientId': 'cli-reopened',
                  'host': {'home': '/Users/test'},
                },
              }));
            } else if (ep == 'workspace/follow') {
              workspacesHits++;
              ws.add(jsonEncode({
                'type': 'item',
                'streamId': sid,
                'value': {
                  'items': [
                    {
                      'id': 'w-$workspacesHits',
                      'path': '/tmp/w$workspacesHits',
                      'title': 'w$workspacesHits',
                      'sessionIds': const <String>[],
                    },
                  ],
                  'pinnedSessionIds': const <String>[],
                  'archivedSessionIds': const <String>[],
                },
              }));
            }
          }
        });
        return;
      }
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    });

    final client = GbridgeClient(
      HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
    );
    addTearDown(client.dispose);

    client.enableVanillaDirectMode(dshVersion: '0.2.4', hostName: 'stock-dsh');
    await client.stream.connect();

    // Wait for $events reopen after initial handshake stream-end
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (DateTime.now().isBefore(deadline) && eventsConnections < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(eventsConnections, greaterThanOrEqualTo(2));

    // Adapter cache invalidates cleanly on resetConnectionPool()
    final ws1 = await client.listWorkspaces();
    expect(((ws1['workspaces'] as List).first as Map)['workspaceId'], 'w-1');
    final wsCached = await client.listWorkspaces();
    expect(((wsCached['workspaces'] as List).first as Map)['workspaceId'], 'w-1');
    expect(workspacesHits, 1);

    client.resetConnectionPool();
    final ws2 = await client.listWorkspaces();
    expect(((ws2['workspaces'] as List).first as Map)['workspaceId'], 'w-2');
    expect(workspacesHits, 2);
  });

  test('Vanilla direct WS 401 and 403 map to GbridgeException(gbridge/unauthorized) and ConnectionPhase.needsAuth',
      () async {
    for (final rejectStatus in [HttpStatus.unauthorized, HttpStatus.forbidden]) {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        req.response.statusCode = rejectStatus;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'bad-token',
        ),
        autoReconnect: true,
      );
      addTearDown(client.dispose);

      client.enableVanillaDirectMode(dshVersion: '0.2.4', hostName: 'stock-dsh');
      final phases = <ConnectionPhase>[];
      final sub = client.stream.phases.listen(phases.add);
      addTearDown(sub.cancel);

      await expectLater(
        client.stream.connect(),
        throwsA(isA<GbridgeException>()
            .having((e) => e.status, 'status', rejectStatus)
            .having((e) => e.code, 'code', 'gbridge/unauthorized')),
      );
      expect(client.stream.phase, ConnectionPhase.needsAuth);
      await Future<void>.delayed(Duration.zero);
      expect(phases, contains(ConnectionPhase.needsAuth));
    }
  });

  test('VanillaDshMuxEngine enters 30s +/- 20% slow-poll after 10 failures and self-heals instead of giving up',
      () async {
    var openAttempts = 0;
    final recordedReconnectDelaysMs = <int>[];
    final pendingTimers = <({Duration duration, void Function() callback})>[];

    final engine = VanillaDshMuxEngine(
      normalizer: VanillaDshNormalizer(),
      autoReconnect: true,
      openSocket: (path) async {
        openAttempts++;
        if (openAttempts <= VanillaDshMuxEngine.maxAutoReconnectAttempts + 2) {
          throw const GbridgeException(
            status: 503,
            code: 'gbridge/ws_unavailable',
            message: 'temporary outage',
          );
        }
        return _FakeMuxRawWebSocket(
          onSend: (raw, controller) {
            final msg = jsonDecode(raw) as Map<String, dynamic>;
            if (msg['type'] == 'open' && msg['endpoint'] == r'$events') {
              scheduleMicrotask(() {
                if (!controller.isClosed) {
                  controller.add(jsonEncode({
                    'type': 'item',
                    'streamId': msg['streamId'],
                    'value': {
                      'type': 'ready',
                      'clientId': 'cli-healed',
                      'host': {'home': '/tmp/healed'},
                    },
                  }));
                }
              });
            }
          },
        );
      },
    );
    addTearDown(engine.dispose);

    final phases = <ConnectionPhase>[];
    final sub = engine.phases.listen(phases.add);
    addTearDown(sub.cancel);

    await runZoned(
      () async {
        // Initial attempt #1 fails and schedules reconnect #1.
        await expectLater(engine.connect(), throwsA(isA<GbridgeException>()));
        expect(engine.phase, ConnectionPhase.reconnecting);

        // Drive attempts #2..#13 deterministically through intercepted reconnect timers.
        while (openAttempts < VanillaDshMuxEngine.maxAutoReconnectAttempts + 3) {
          expect(pendingTimers, isNotEmpty);
          final next = pendingTimers.removeAt(0);
          recordedReconnectDelaysMs.add(next.duration.inMilliseconds);
          next.callback();
          // Let async openSocket + catch + scheduleReconnect settle.
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);
          if (openAttempts <= VanillaDshMuxEngine.maxAutoReconnectAttempts + 2) {
            expect(engine.phase, ConnectionPhase.reconnecting);
          }
        }
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, f) {
          // Intercept reconnect backoff timers (>= 400ms); pass short timers straight through.
          if (duration.inMilliseconds >= 400) {
            final entry = (duration: duration, callback: f);
            pendingTimers.add(entry);
            return _FakeTimer(() => pendingTimers.remove(entry));
          }
          return parent.createTimer(zone, duration, f);
        },
      ),
    );

    expect(openAttempts, VanillaDshMuxEngine.maxAutoReconnectAttempts + 3);
    expect(engine.phase, ConnectionPhase.connected);
    expect(phases, isNot(contains(ConnectionPhase.disconnected)));
    // Attempts >= 10 (indices 10 and 11) must use 30s +/- 20% slow-poll (24000..36000ms).
    expect(recordedReconnectDelaysMs.length, greaterThanOrEqualTo(12));
    expect(recordedReconnectDelaysMs[10], inInclusiveRange(24000, 36000));
    expect(recordedReconnectDelaysMs[11], inInclusiveRange(24000, 36000));
  });

  test('GbridgeStreamClient consumes _pendingImmediateReconnect in finally when socket closes before welcome',
      () async {
    var attempts = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      attempts++;
      if (attempts <= 3) {
        // Build up backoff (_reconnectAttempt == 3 => ~3.8s-5.7s backoff if not immediate!)
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      if (attempts == 4) {
        // Hold handshake briefly, then close BEFORE welcome so _handleDisconnect bumps _connEpoch!
        await Future<void>.delayed(const Duration(milliseconds: 120));
        await ws.close(WebSocketStatus.goingAway, 'network drop');
        return;
      }
      ws.listen((raw) {
        final msg = jsonDecode(raw as String) as Map<String, dynamic>;
        if (msg['op'] == 'hello') {
          ws.add(jsonEncode({
            'op': 'welcome',
            'v': 1,
            'bootId': 'boot-finally-immediate',
            'latestSeq': 0,
            'resumed': false,
            'pendingInteractions': const <Object>[],
          }));
        }
      });
    });

    final transport = GbridgeHttpTransport(
      HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
    );
    final stream = GbridgeStreamClient(transport, autoReconnect: true);
    addTearDown(() async {
      await stream.dispose();
      transport.close();
    });

    // Fail 3 times directly so _reconnectAttempt >= 3 (normal backoff would be >= 3.8s).
    for (var i = 0; i < 3; i++) {
      await expectLater(stream.connect(), throwsA(isA<WebSocketException>()));
    }

    // Attempt #4 opens WS, then drops before welcome while reconnectNow() is called in-flight.
    final fourthConnect = stream.connect().then<void>((_) {}, onError: (_) {});
    await Future<void>.delayed(const Duration(milliseconds: 40));
    final sw = Stopwatch()..start();
    stream.reconnectNow();
    await fourthConnect;

    final welcome = await stream.welcomes.first.timeout(const Duration(seconds: 2));
    sw.stop();
    expect(welcome.bootId, 'boot-finally-immediate');
    expect(attempts, 5);
    expect(sw.elapsedMilliseconds, lessThan(1500));
  });

  test('VanillaDshMuxEngine consumes _pendingImmediateReconnect in finally when socket closes before ready',
      () async {
    var attempts = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      attempts++;
      if (attempts <= 3) {
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      if (attempts == 4) {
        await Future<void>.delayed(const Duration(milliseconds: 120));
        await ws.close(WebSocketStatus.goingAway, 'handoff drop');
        return;
      }
      ws.listen((raw) {
        if (raw is! String) return;
        final msg = jsonDecode(raw) as Map<String, dynamic>;
        if (msg['type'] == 'open' && msg['endpoint'] == r'$events') {
          ws.add(jsonEncode({
            'type': 'item',
            'streamId': msg['streamId'],
            'value': {
              'type': 'ready',
              'clientId': 'cli-finally-immediate',
              'host': {'home': '/tmp/ok'},
            },
          }));
        }
      });
    });

    final client = GbridgeClient(
      HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
      autoReconnect: true,
    );
    addTearDown(client.dispose);
    client.enableVanillaDirectMode(dshVersion: '0.2.4', hostName: 'stock-dsh');

    // Fail 3 times directly so _reconnectAttempt >= 3 (normal backoff would be >= 4.4s).
    for (var i = 0; i < 3; i++) {
      await expectLater(client.stream.connect(), throwsA(isA<WebSocketException>()));
    }

    final fourthConnect = client.stream.connect().then<void>((_) {}, onError: (_) {});
    await Future<void>.delayed(const Duration(milliseconds: 40));
    final sw = Stopwatch()..start();
    client.stream.reconnectNow();
    await fourthConnect;

    final welcome = await client.stream.welcomes.first.timeout(const Duration(seconds: 2));
    sw.stop();
    expect(welcome.bootId, startsWith('vanilla-'));
    expect(client.stream.phase, ConnectionPhase.connected);
    expect(attempts, 5);
    expect(sw.elapsedMilliseconds, lessThan(1500));
  });

  test('GbridgeStreamClient heartbeat retry timer stays strictly below periodMs - pongTimeoutMs for short periods',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    final receivedPingIds = <String?>[];
    server.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((raw) {
        final msg = jsonDecode(raw as String) as Map<String, dynamic>;
        if (msg['op'] == 'hello') {
          ws.add(jsonEncode({
            'op': 'welcome',
            'v': 1,
            'bootId': 'boot-short-hb',
            'latestSeq': 0,
            'resumed': false,
            'heartbeatMs': 8000,
            'pendingInteractions': const <Object>[],
          }));
        } else if (msg['op'] == 'ping') {
          receivedPingIds.add(msg['id']?.toString());
          // Intentionally withhold pong to simulate a blackholed socket.
        }
      });
    });

    final transport = GbridgeHttpTransport(
      HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
    );
    final stream = GbridgeStreamClient(transport, autoReconnect: false);
    addTearDown(() async {
      await stream.dispose();
      transport.close();
    });

    Duration? periodicDuration;
    void Function(Timer)? periodicCallback;
    Duration? primaryPongDuration;
    final retryTimerArmed = Completer<({Duration duration, void Function() callback})>();

    await runZoned(
      () async {
        await stream.connect();
        expect(stream.phase, ConnectionPhase.connected);
        expect(periodicDuration, const Duration(milliseconds: 8000));
        expect(periodicCallback, isNotNull);

        // Trigger the 8000ms heartbeat tick right away -> arms primary 4800ms pong timer.
        periodicCallback!(_FakeTimer(() {}));
        expect(primaryPongDuration, const Duration(milliseconds: 4800));

        // Let the real 4800ms primary pong timer fire so `sinceLastInbound >= 4800` holds,
        // which sends the retry ping and arms the retry timer.
        final retry = await retryTimerArmed.future.timeout(const Duration(seconds: 7));
        expect(retry.duration.inMilliseconds, greaterThanOrEqualTo(1000));
        expect(retry.duration.inMilliseconds, lessThan(8000 - 4800));
        expect(retry.duration, const Duration(milliseconds: 2700));

        // Give the loopback socket a moment to deliver the retry ping frame to the server.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(receivedPingIds.any((id) => id != null && id.startsWith('retry-')), isTrue);

        // Firing the retry timer (before the next 8000ms tick) disconnects the blackholed socket.
        retry.callback();
        expect(stream.phase, ConnectionPhase.disconnected);
      },
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, period, f) {
          if (period == const Duration(milliseconds: 8000)) {
            periodicDuration = period;
            periodicCallback = f;
            return _FakeTimer(() {});
          }
          return parent.createPeriodicTimer(zone, period, f);
        },
        createTimer: (self, parent, zone, duration, f) {
          if (duration == const Duration(milliseconds: 4800)) {
            primaryPongDuration = duration;
            return parent.createTimer(zone, duration, f);
          }
          if (primaryPongDuration != null &&
              !retryTimerArmed.isCompleted &&
              duration.inMilliseconds >= 1000 &&
              duration.inMilliseconds <= 5000) {
            retryTimerArmed.complete((duration: duration, callback: f));
            return _FakeTimer(() {});
          }
          return parent.createTimer(zone, duration, f);
        },
      ),
    );
  });

  test('exchangeAuthToken uses _closeRequestWithTimeout and cleans up late responses without leaking or throwing',
      () async {
    final rawServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(rawServer.close);

    final acceptedSockets = <Socket>[];
    addTearDown(() async {
      for (final s in acceptedSockets) {
        try {
          s.destroy();
        } catch (_) {}
      }
    });

    rawServer.listen((socket) {
      acceptedSockets.add(socket);
      socket.listen(
        (_) {
          // Delay response headers past the transport timeout so the late response
          // arrives after timeout and must be cleanly cancelled by _closeRequestWithTimeout.
          Timer(const Duration(milliseconds: 420), () {
            try {
              const body = 'late-body';
              socket.write(
                'HTTP/1.1 200 OK\r\n'
                'Set-Cookie: dsh-auth-v1=late-cookie; Path=/\r\n'
                'Content-Length: ${body.length}\r\n'
                'Connection: close\r\n'
                '\r\n'
                '$body',
              );
              unawaited(socket.close().catchError((_) {}));
            } catch (_) {}
          });
        },
        onError: (_) {},
      );
    });

    final uncaughtErrors = <Object>[];
    await runZonedGuarded(() async {
      final transport = GbridgeHttpTransport(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${rawServer.port}'),
          token: 'tok-slow',
        ),
        timeout: const Duration(milliseconds: 300),
      );
      addTearDown(transport.close);

      final sw = Stopwatch()..start();
      final ok = await transport.exchangeAuthToken();
      sw.stop();

      expect(ok, isFalse);
      expect(transport.cookieHeader, isNull);
      expect(sw.elapsedMilliseconds, lessThan(1200));

      // Allow the delayed server write to arrive and ensure zero uncaught async errors.
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }, (err, _) {
      uncaughtErrors.add(err);
    });

    expect(uncaughtErrors, isEmpty);
  });

  test('reconnectNow() during an in-flight connect rejected with 401/403 stays in needsAuth without reconnecting',
      () async {
    for (final statusCode in [HttpStatus.unauthorized, HttpStatus.forbidden]) {
      var wsAttempts = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.uri.path.contains('/stream')) {
          wsAttempts++;
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
        req.response.statusCode = statusCode;
        await req.response.close();
      });

      final transport = GbridgeHttpTransport(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'bad-token',
        ),
      );
      final stream = GbridgeStreamClient(
        transport,
        autoReconnect: true,
      );
      addTearDown(() async {
        await stream.dispose();
        transport.close();
      });

      final firstConnect = stream.connect().then<void>((_) {}, onError: (_) {});
      await Future<void>.delayed(const Duration(milliseconds: 25));
      // Queues `_pendingImmediateReconnect = true` while handshake is in flight.
      stream.reconnectNow();
      await firstConnect;
      final attemptsAtSettle = wsAttempts;

      // Give queued microtasks and timers a chance to fire if the guard were broken.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(stream.phase, ConnectionPhase.needsAuth, reason: 'HTTP $statusCode must stay in needsAuth');
      expect(wsAttempts, attemptsAtSettle, reason: 'HTTP $statusCode must not trigger a deferred reconnectNow()');
    }
  });

  test('transport_web.dart clears _pendingImmediateReconnect on auth rejection and guards needsAuth in finally', () {
    final candidate = File('lib/src/transport_web.dart');
    final webFile = candidate.existsSync()
        ? candidate
        : File('packages/gbridge-client-dart/lib/src/transport_web.dart');
    expect(webFile.existsSync(), isTrue, reason: 'transport_web.dart must be readable');
    final source = webFile.readAsStringSync();

    final authRejectedBlock = RegExp(
      r'if\s*\(isAuthRejected\)\s*\{[^}]*_pendingImmediateReconnect\s*=\s*false;[^}]*_setPhase\(ConnectionPhase\.needsAuth\);[^}]*\}',
      dotAll: true,
    );
    expect(authRejectedBlock.hasMatch(source), isTrue,
        reason: 'transport_web.dart must clear _pendingImmediateReconnect when isAuthRejected');

    final revokedBlock = RegExp(
      r'if\s*\(isRevoked\)\s*\{[^}]*_pendingImmediateReconnect\s*=\s*false;[^}]*_setPhase\(ConnectionPhase\.needsAuth\);[^}]*\}',
      dotAll: true,
    );
    expect(revokedBlock.hasMatch(source), isTrue,
        reason: 'transport_web.dart must clear _pendingImmediateReconnect when isRevoked');

    final finallyGuard = RegExp(
      r'if\s*\(_activeConnects\s*==\s*0\s*&&\s*_pendingImmediateReconnect\)\s*\{[^}]*'
      r'_phase\s*!=\s*ConnectionPhase\.needsAuth[^}]*scheduleMicrotask\(reconnectNow\);',
      dotAll: true,
    );
    expect(finallyGuard.hasMatch(source), isTrue,
        reason: 'transport_web.dart finally block must not schedule reconnectNow() when phase is needsAuth');
  });
}

class _FakeTimer implements Timer {
  _FakeTimer(this._onCancel);

  final void Function() _onCancel;
  bool _active = true;

  @override
  void cancel() {
    if (_active) {
      _active = false;
      _onCancel();
    }
  }

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

class _FakeMuxRawWebSocket implements GbridgeRawWebSocket {
  _FakeMuxRawWebSocket({required this.onSend});

  final void Function(String data, StreamController<String> inbound) onSend;
  final _messages = StreamController<String>.broadcast();
  final _done = Completer<void>();
  bool _closed = false;

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<void> get done => _done.future;

  @override
  void sendText(String text) {
    if (!_closed) onSend(text, _messages);
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (_closed) return;
    _closed = true;
    await _messages.close();
    if (!_done.isCompleted) _done.complete();
  }
}
