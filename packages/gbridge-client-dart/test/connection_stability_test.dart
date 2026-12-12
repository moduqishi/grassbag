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
}
