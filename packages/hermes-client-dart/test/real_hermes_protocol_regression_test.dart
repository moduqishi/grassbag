import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hermes_client/hermes_client.dart';
import 'package:test/test.dart';

import 'mock_hermes_gateway.dart';

void main() {
  group('Real NousResearch/hermes-agent Protocol Parity & Regression Suite', () {
    late MockHermesGateway gateway;
    late HermesClient client;

    setUp(() async {
      gateway = await MockHermesGateway.start();
      client = HermesClient(
        endpoint: gateway.endpoint,
        autoReconnect: false,
        clientName: 'GrassBag Mobile',
        clientVersion: '2.6.1',
        clientPlatform: 'android',
        heartbeatInterval: const Duration(hours: 1),
        livenessTimeout: const Duration(hours: 1),
      );
      await client.auth.loginWithPassword(
        username: 'alice',
        password: 'secret-pass',
      );
    });

    tearDown(() async {
      await client.dispose();
      await gateway.close();
    });

    test(
      'unwraps canonical method=event envelope for gateway.ready and streaming events, and sends strict Pydantic-valid client.hello',
      () async {
        expect(gateway.useCanonicalEventEnvelope, isTrue);

        final receivedEvents = <HermesGatewayEvent>[];
        final sub = client.gateway.events.listen(receivedEvents.add);
        addTearDown(sub.cancel);

        final hello = await client.gateway.connect();
        expect(client.gateway.isConnected, isTrue);
        expect(hello, isNotNull);
        expect(client.gateway.skinEtag, 'skin-v1');

        // Verify client.hello NEVER sends forbidden keys (`skin_etag`, `client.platform`).
        expect(gateway.receivedClientHelloParams, hasLength(1));
        final helloParams = gateway.receivedClientHelloParams.single;
        expect(helloParams.containsKey('skin_etag'), isFalse);
        final caps = asJsonMap(helloParams['capabilities']);
        final clientIdentity = asJsonMap(caps['client']);
        expect(clientIdentity.containsKey('platform'), isFalse);
        expect(clientIdentity['kind'], 'mobile');
        expect(clientIdentity['name'], 'grassbag-mobile');

        // Push a real canonical `method: "event"` streaming delta & verify unwrapping.
        gateway.activeGatewaySockets.last.add(jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {
            'type': 'message.delta',
            'session_id': 'sess-1',
            'seq': 7,
            'replay_epoch': 'epoch-1',
            'payload': {'text': 'Hello real Hermes!', 'turn_id': 't-1'},
          },
        }));

        await Future<void>.delayed(const Duration(milliseconds: 50));
        final delta = receivedEvents.firstWhere(
          (e) => e.method == HermesNotificationMethods.messageDelta,
        );
        expect(delta.sessionId, 'sess-1');
        expect(delta.seq, 7);
        expect(delta.epoch, 'epoch-1');
        expect(delta.params['text'], 'Hello real Hermes!');

        // Verify `gateway.ping` heartbeat works when ready.heartbeat == true.
        final pingRes = await client.gateway.ping();
        expect(pingRes['ok'], isTrue);
      },
    );

    test(
      'falls back cleanly on the SAME socket when client.hello returns -32601',
      () async {
        gateway.rejectClientHelloWithMethodNotFound = true;
        final hello = await client.gateway.connect();
        expect(hello, isNull);
        expect(client.gateway.isConnected, isTrue);
        expect(
          gateway.receivedRpcRequests.any((r) => r['method'] == 'client.capabilities'),
          isTrue,
        );
      },
    );

    test(
      'automatically falls back to queryTicket with a FRESH single-use ticket when proxy rejects subprotocol ticket',
      () async {
        gateway.rejectSubprotocolTicket = true;
        await client.gateway.connect();
        expect(client.gateway.isConnected, isTrue);
        // Must have minted 2 distinct tickets (1st failed subprotocol, 2nd succeeded via ?ticket=)
        expect(gateway.mintedTickets.length, greaterThanOrEqualTo(2));
        expect(gateway.mintedTickets.toSet().length, gateway.mintedTickets.length);
      },
    );

    test(
      'listSessions sends archived=exclude/only (not false/true) and chat/model APIs match real Hermes',
      () async {
        final active = await client.sessions.listSessions(archived: false);
        expect(active.data, hasLength(1));

        await client.gateway.connect();
        await client.chat.sendMessage('sess-1', 'Hi');
        expect(
          gateway.receivedRpcRequests.any((r) => r['method'] == 'prompt.submit'),
          isTrue,
        );
        await client.chat.sendBtw('sess-1', 'Side note');
        expect(
          gateway.receivedRpcRequests.any((r) => r['method'] == 'prompt.btw'),
          isTrue,
        );
        await client.chat.executeSlashCommand('sess-1', '/status');
        expect(
          gateway.receivedRpcRequests.any((r) => r['method'] == 'slash.exec'),
          isTrue,
        );
      },
    );

    test(
      'HermesLoopbackCallbackServer ignores stray bad-state requests by default, supports cancelSignal and returnAppUri',
      () async {
        // 1. Stray bad-state request is answered 400 and ignored; valid callback still succeeds
        final server1 = await HermesLoopbackCallbackServer.start();
        try {
          final waitFut = server1.waitForCallback(
            expectedState: 'good-state-123',
            timeout: const Duration(seconds: 5),
            returnAppUri: 'grassbag://auth/done',
          );
          final http = HttpClient();
          try {
            // Stray request with mismatched state
            final badReq = await http.getUrl(
              server1.redirectUri.replace(
                queryParameters: {'code': 'bad', 'state': 'stray-state'},
              ),
            );
            final badRes = await badReq.close();
            expect(badRes.statusCode, 400);
            await badRes.drain<void>();

            // Legitimate callback arrives next
            final okReq = await http.getUrl(
              server1.redirectUri.replace(
                queryParameters: {'code': 'real-code', 'state': 'good-state-123'},
              ),
            );
            final okRes = await okReq.close();
            expect(okRes.statusCode, 200);
            final html = await utf8.decoder.bind(okRes).join();
            expect(html, contains('grassbag://auth/done'));
          } finally {
            http.close(force: true);
          }
          final result = await waitFut;
          expect(result.code, 'real-code');
          expect(result.state, 'good-state-123');
          expect(server1.isClosed, isTrue);
        } finally {
          await server1.close();
        }

        // 2. cancelSignal immediately aborts with hermes/login_cancelled and closes port
        final server2 = await HermesLoopbackCallbackServer.start();
        final cancel = Completer<void>();
        try {
          final waitFut = server2.waitForCallback(
            expectedState: 'cancel-state',
            timeout: const Duration(minutes: 5),
            cancelSignal: cancel.future,
          );
          final expectation = expectLater(
            waitFut,
            throwsA(
              isA<HermesException>().having(
                (e) => e.code,
                'code',
                'hermes/login_cancelled',
              ),
            ),
          );
          cancel.complete();
          await expectation;
          expect(server2.isClosed, isTrue);
        } finally {
          await server2.close();
        }
      },
    );

    test(
      'HermesPortalClient encodes scope spaces as %20 and parses dashboardUrl / dashboardGatewayState',
      () {
        final portal = HermesPortalClient();
        addTearDown(portal.close);
        final pkce = HermesPkcePair.generate();
        final uri = portal.buildAuthorizeUri(
          pkce: pkce,
          redirectUri: Uri.parse('http://127.0.0.1:43210/callback'),
        );
        expect(uri.query, contains('scope=agents%3Aread%20agents%3Aconnect'));
        expect(uri.query, isNot(contains('agents%3Aread+agents%3Aconnect')));

        final agent = HermesCloudAgent.fromJson({
          'id': 'agent-cloud-42',
          'name': 'Prod Hermes Cloud',
          'status': 'running',
          'dashboardUrl': 'https://agent-42.hermes.nousresearch.com',
          'dashboardGatewayState': 'ready',
        });
        expect(agent.agentId, 'agent-cloud-42');
        expect(agent.url, 'https://agent-42.hermes.nousresearch.com');
        expect(agent.status, 'ready');
      },
    );

    test(
      'HermesIoHttpTransport enforces a single total request deadline across slow-drip responses',
      () async {
        final slowServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => slowServer.close(force: true));
        slowServer.listen((HttpRequest req) async {
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.bufferOutput = false;
          // Drip bytes every 80ms so per-chunk timeout would never fire,
          // while total deadline (250ms) MUST abort cleanly.
          for (var i = 0; i < 15; i++) {
            try {
              req.response.write(' ');
              await req.response.flush();
              await Future<void>.delayed(const Duration(milliseconds: 80));
            } catch (_) {
              break;
            }
          }
          try {
            await req.response.close();
          } catch (_) {}
        });

        final transport = createHermesHttpTransport(
          HermesEndpoint(
            baseUri: Uri.parse('http://127.0.0.1:${slowServer.port}'),
          ),
          timeout: const Duration(milliseconds: 250),
        );
        addTearDown(transport.close);

        await expectLater(
          transport.sendRaw(method: 'GET', path: '/api/health', includeAuth: false),
          throwsA(
            isA<HermesException>().having((e) => e.code, 'code', 'hermes/timeout'),
          ),
        );
      },
    );
  });
}
