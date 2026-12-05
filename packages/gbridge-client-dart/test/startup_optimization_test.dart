import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  test('probeHost(includeBootstrap: true) returns HostProbeFull.bootstrapPayload in 1 RTT without calling /capabilities',
      () async {
    final hitPaths = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      hitPaths.add(req.uri.path);
      req.response.headers.contentType = ContentType.json;
      if (req.uri.path == '/gbridge/v1/bootstrap') {
        req.response.write(jsonEncode({
          'v': 1,
          'capabilities': {
            'bridgeVersion': '0.2.0',
            'dshVersion': '0.2.4',
            'protocolVersion': 1,
            'authMode': 'none',
            'domains': {'chat': {'ok': true}, 'workspaces': {'ok': true}},
          },
          'sessionsOk': true,
          'sessions': [
            {'id': 'boot-s1', 'title': 'Single-RTT Session', 'updatedAt': 1700000000000},
          ],
          'workspacesOk': true,
          'workspaces': [
            {'id': 'ws-1', 'name': 'repo', 'rootPath': '/tmp/repo', 'sessionIds': ['boot-s1']},
          ],
          'modelsOk': true,
          'models': {'catalog': {'groups': []}},
        }));
      } else {
        req.response.statusCode = HttpStatus.notFound;
        req.response.write(jsonEncode({'error': 'unexpected_path'}));
      }
      await req.response.close();
    });

    final client = GbridgeClient(
      HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
    );
    addTearDown(client.dispose);

    final probe = await client.probeHost(includeBootstrap: true);
    expect(probe, isA<HostProbeFull>());
    final full = probe as HostProbeFull;
    expect(full.capabilities.bridgeVersion, '0.2.0');
    expect(full.bootstrapPayload, isNotNull);
    expect((full.bootstrapPayload!['sessions'] as List).length, 1);
    expect(hitPaths, ['/gbridge/v1/bootstrap']);
  });

  test('probeHost(includeBootstrap: true) falls back cleanly to /capabilities on 404 from older gbridge servers',
      () async {
    final hitPaths = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      hitPaths.add(req.uri.path);
      req.response.headers.contentType = ContentType.json;
      if (req.uri.path == '/gbridge/v1/bootstrap') {
        req.response.statusCode = HttpStatus.notFound;
        req.response.write(jsonEncode({'error': 'not_found'}));
      } else if (req.uri.path == '/gbridge/v1/capabilities') {
        req.response.write(jsonEncode({
          'bridgeVersion': '0.1.0',
          'dshVersion': '0.2.2',
          'protocolVersion': 1,
          'authMode': 'none',
          'domains': {'chat': {'ok': true}},
        }));
      } else {
        req.response.statusCode = HttpStatus.notFound;
        req.response.write(jsonEncode({'error': 'not_found'}));
      }
      await req.response.close();
    });

    final client = GbridgeClient(
      HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
    );
    addTearDown(client.dispose);

    final probe = await client.probeHost(includeBootstrap: true);
    expect(probe, isA<HostProbeFull>());
    final full = probe as HostProbeFull;
    expect(full.capabilities.bridgeVersion, '0.1.0');
    expect(full.bootstrapPayload, isNull);
    expect(hitPaths, ['/gbridge/v1/bootstrap', '/gbridge/v1/capabilities']);
  });

  test('Vanilla Direct probeHost seeds initialSessionsRaw so enableVanillaDirectMode skips duplicate session/list',
      () async {
    var sessionListHits = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      if (req.uri.path == '/gbridge/v1/bootstrap' || req.uri.path == '/gbridge/v1/capabilities') {
        req.response.statusCode = HttpStatus.notFound;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'error': 'not_found'}));
        await req.response.close();
        return;
      }
      if (req.uri.path == '/plugins/events') {
        req.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
        req.response.write('event: version\ndata: {"version":"0.2.4"}\n\n');
        await req.response.close();
        return;
      }
      if (req.uri.path == '/api/session/list') {
        sessionListHits++;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'result': {
            'kind': 'value',
            'value': [
              {'sessionId': 'van-1', 'title': 'Vanilla Seeded Chat', 'cwd': '/work/app', 'updatedAt': 1700000000000},
            ],
          },
        }));
        await req.response.close();
        return;
      }
      if (req.uri.path == '/api/workspace/list') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'result': {'kind': 'value', 'value': []},
        }));
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    });

    final client = GbridgeClient(
      HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
    );
    addTearDown(client.dispose);

    final probe = await client.probeHost(includeBootstrap: true);
    expect(probe, isA<HostProbeVanillaDirect>());
    final vanilla = probe as HostProbeVanillaDirect;
    expect(vanilla.initialSessionsRaw, isNotNull);
    expect(sessionListHits, 1);

    client.enableVanillaDirectMode(
      dshVersion: vanilla.dshVersion,
      initialSessionsRaw: vanilla.initialSessionsRaw,
    );
    final sessions = await client.listSessions();
    expect(sessions.length, 1);
    expect(sessions.first.id, 'van-1');
    expect(sessions.first.title, 'Vanilla Seeded Chat');
    // Must reuse the probe's `session/list` response without firing a duplicate HTTP request!
    expect(sessionListHits, 1);
  });

  test('/gbridge/v1/stream WebSocket connects directly with Bearer token without blocking on exchangeAuthToken',
      () async {
    var rootTokenExchanges = 0;
    String? wsAuthHeader;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      if (req.uri.path == '/' && req.uri.queryParameters.containsKey('token')) {
        rootTokenExchanges++;
        req.response.statusCode = HttpStatus.ok;
        req.response.write('ok');
        await req.response.close();
        return;
      }
      if (req.uri.path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
        wsAuthHeader = req.headers.value(HttpHeaders.authorizationHeader);
        final ws = await WebSocketTransformer.upgrade(req);
        ws.add(jsonEncode({
          'op': 'welcome',
          'bootId': 'boot-direct-ws',
          'currentSeq': 1,
          'resumed': false,
          'heartbeatMs': 20000,
          'pendingInteractions': const [],
        }));
        ws.listen((_) {}, onDone: () {});
        return;
      }
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    });

    final client = GbridgeClient(
      HostEndpoint.http(
        baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
        token: 'bearer-fast-123',
      ),
    );
    addTearDown(client.dispose);

    final connectedCompleter = Completer<void>();
    final sub = client.stream.phases.listen((phase) {
      if (phase == ConnectionPhase.connected && !connectedCompleter.isCompleted) {
        connectedCompleter.complete();
      }
    });
    addTearDown(sub.cancel);

    await client.stream.connect();
    await connectedCompleter.future.timeout(const Duration(seconds: 3));
    expect(wsAuthHeader, 'Bearer bearer-fast-123');
    expect(rootTokenExchanges, 0, reason: 'Bearer /gbridge/ WS upgrade must not block on GET /?token=... first');
  });
}
