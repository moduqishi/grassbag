import 'dart:async';

import 'package:hermes_client/hermes_client.dart';
import 'package:test/test.dart';

import 'mock_hermes_gateway.dart';

void main() {
  group('Suite 4 & 5: Bidirectional /api/ws JSON-RPC 2.0, Handshake, 21 Reverse Requests, 83 Notifications & Reconnect', () {
    late MockHermesGateway gateway;
    late HermesClient client;

    setUp(() async {
      gateway = await MockHermesGateway.start();
      client = HermesClient(
        endpoint: gateway.endpoint,
        heartbeatInterval: const Duration(seconds: 60),
        livenessTimeout: const Duration(seconds: 60),
      );
      await client.auth.loginWithPasswordNative(
        username: 'alice',
        password: 'secret-pass',
      );
    });

    tearDown(() async {
      await client.dispose();
      await gateway.close();
    });

    test('connects via Sec-WebSocket-Protocol one-time ticket and folds client.hello with server_requests:true & desktop_local:false', () async {
      client.gateway.trackSession('sess-1', watermark: 10, epoch: 'ep-1', profile: 'default');
      final hello = await client.gateway.connect();

      expect(client.gateway.isConnected, isTrue);
      expect(hello, isNotNull);
      expect(gateway.mintedTickets, hasLength(1));

      // Verify WS upgrade did NOT expose ticket or token in URL query string!
      final wsUpgradeReq = gateway.recordedRequests.firstWhere(
        (r) => r['path'] == '/api/ws',
      );
      expect((wsUpgradeReq['query'] as Map).isEmpty, isTrue);
      expect(
        (wsUpgradeReq['headers'] as Map)['sec-websocket-protocol'],
        contains('hermes-gateway-ticket.'),
      );

      // Verify folded client.hello parameters
      expect(gateway.receivedClientHelloParams, hasLength(1));
      final helloParams = gateway.receivedClientHelloParams.first;
      final caps = asJsonMap(helloParams['capabilities']);
      expect(caps['server_requests'], isTrue);
      expect(caps['desktop_local'], isFalse);
      expect(asJsonMap(helloParams['watermarks'])['sess-1'], 10);
      expect(asJsonMap(helloParams['session_epochs'])['sess-1'], 'ep-1');
      expect(helloParams['replay_budget_bytes'], 4 * 1024 * 1024);
    });

    test('processes client.hello single-RTT replay, truncated flag, and open_requests recovery', () async {
      gateway.nextPerSessionReplay = [
        {
          'session_id': 'sess-1',
          'truncated': true,
          'epoch': 'ep-2',
          'events': [
            {
              'method': 'message.delta',
              'params': {'session_id': 'sess-1', 'seq': 42, 'delta': 'hi'},
            },
          ],
        },
      ];
      gateway.nextOpenRequests = [
        {
          'id': 'open-req-1',
          'method': 'approval',
          'params': {'session_id': 'sess-1', 'command': 'rm -rf /tmp/foo'},
        },
      ];

      final truncatedEvents = <HermesReplayTruncatedEvent>[];
      final receivedEvents = <HermesGatewayEvent>[];
      final recoveredRequests = <HermesServerRequest>[];

      client.gateway.replayTruncated.listen(truncatedEvents.add);
      client.gateway.events.listen(receivedEvents.add);
      client.gateway.registerServerRequestHandler('approval', (req) {
        recoveredRequests.add(req);
        return {'decision': 'allow-once'};
      });

      await client.gateway.connect();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(truncatedEvents, hasLength(1));
      expect(truncatedEvents.first.sessionId, 'sess-1');
      expect(truncatedEvents.first.newEpoch, 'ep-2');
      expect(receivedEvents.any((e) => e.method == 'message.delta'), isTrue);
      expect(client.gateway.watermarks['sess-1'], 42);
      expect(recoveredRequests, hasLength(1));
      expect(recoveredRequests.first.recoveredFromReplay, isTrue);
    });

    test('handles registered reverse requests and IMMEDIATELY returns -32601 for unhandled reverse requests', () async {
      await client.gateway.connect();

      // Catalog sanity check: all 21 reverse requests & 83+ notification methods defined
      expect(HermesServerRequestMethods.all, hasLength(21));
      expect(HermesNotificationMethods.all.length, greaterThanOrEqualTo(83));

      // 1. Registered handler (`approval`) returns client decision
      client.gateway.registerServerRequestHandler(
        HermesServerRequestMethods.approval,
        (req) => {'decision': 'allow-session', 'request_id': req.id},
      );
      final approvalResp = await gateway.sendServerReverseRequest(
        id: 'srv-req-1',
        method: HermesServerRequestMethods.approval,
        params: {'session_id': 'sess-1', 'command': 'git status'},
      );
      expect(asJsonMap(approvalResp['result'])['decision'], 'allow-session');

      // 2. Unhandled reverse request (`device.exec`) MUST immediately reply -32601
      //    so Hermes Gateway never blocks for 300s!
      final sw = Stopwatch()..start();
      final unhandledResp = await gateway.sendServerReverseRequest(
        id: 'srv-req-2',
        method: HermesServerRequestMethods.deviceExec,
        params: {'cmd': 'ls'},
      );
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(1000));
      final err = asJsonMap(unhandledResp['error']);
      expect(err['code'], -32601);
      expect(err['message'], contains('device.exec'));
    });

    test('classifies Server -> Client notifications and advances per-session watermark monotonically', () async {
      await client.gateway.connect();
      final captured = <HermesGatewayEvent>[];
      final sub = client.gateway.events.listen(captured.add);

      gateway.pushNotification('message.delta', {
        'session_id': 'sess-1',
        'seq': 5,
        'delta': 'Hello',
      });
      gateway.pushNotification('tool.start', {
        'session_id': 'sess-1',
        'seq': 3, // out-of-order lower seq must NOT regress watermark
        'tool': 'terminal',
      });
      gateway.pushNotification('subagent.progress', {
        'session_id': 'sess-1',
        'seq': 8,
        'subagent_id': 'sub-1',
      });
      gateway.pushNotification('sessions.changed', {'reason': 'updated'});

      await Future<void>.delayed(const Duration(milliseconds: 80));
      await sub.cancel();

      expect(client.gateway.watermarks['sess-1'], 8);
      expect(
        captured.firstWhere((e) => e.method == 'message.delta').category,
        HermesEventCategory.streaming,
      );
      expect(
        captured.firstWhere((e) => e.method == 'tool.start').category,
        HermesEventCategory.tools,
      );
      expect(
        captured.firstWhere((e) => e.method == 'subagent.progress').category,
        HermesEventCategory.subagent,
      );
      expect(
        captured.firstWhere((e) => e.method == 'sessions.changed').isChangeSignal,
        isTrue,
      );
    });

    test('sends Control Lane RPCs (interrupt, steer, redirect, approval.respond, clarify.respond)', () async {
      await client.gateway.connect();

      final r1 = await client.gateway.interruptSession('sess-1');
      final r2 = await client.gateway.steerSession('sess-1', 'focus on tests');
      final r3 = await client.gateway.redirectSession('sess-1', 'pivot now');
      final r4 = await client.gateway.respondApproval(
        'req-1',
        decision: 'allow-once',
        sessionId: 'sess-1',
      );
      final r5 = await client.gateway.respondClarify(
        'clarify-1',
        answer: 'Option B',
        sessionId: 'sess-1',
      );

      expect(r1['method'], 'session.interrupt');
      expect(r2['method'], 'session.steer');
      expect(r3['method'], 'session.redirect');
      expect(r4['method'], 'approval.respond');
      expect(r5['method'], 'clarify.respond');
    });

    test('on WS close 4001 triggers Singleflight refresh and reconnects with a BRAND NEW single-use ticket', () async {
      await client.gateway.connect();
      expect(gateway.wsUpgradeCount, 1);
      final firstTicket = gateway.mintedTickets.first;

      final reconnected = Completer<void>();
      final sub = client.gateway.phases.listen((phase) {
        if (phase == HermesConnectionPhase.connected &&
            gateway.wsUpgradeCount >= 2 &&
            !reconnected.isCompleted) {
          reconnected.complete();
        }
      });

      // Force server-side auth expiry close (4001)
      await gateway.closeLatestGatewaySocket(
        HermesWsCloseCode.unauthorized,
        'token_expired',
      );
      await reconnected.future.timeout(const Duration(seconds: 5));
      await sub.cancel();

      expect(gateway.refreshCount, 1);
      expect(gateway.wsUpgradeCount, 2);
      expect(gateway.mintedTickets, hasLength(2));
      expect(gateway.mintedTickets.last, isNot(firstTicket));
    });

    test('liveness watchdog forces reconnect when no inbound frames arrive within timeout', () async {
      final watchdogClient = HermesClient(
        endpoint: gateway.endpoint,
        initialCredentials: client.auth.credentials,
        heartbeatInterval: const Duration(seconds: 60),
        livenessTimeout: const Duration(milliseconds: 180),
        initialReconnectDelay: const Duration(milliseconds: 50),
      );
      try {
        await watchdogClient.gateway.connect();
        expect(gateway.wsUpgradeCount, 1);

        final reconnected = Completer<void>();
        final sub = watchdogClient.gateway.phases.listen((p) {
          if (p == HermesConnectionPhase.connected &&
              gateway.wsUpgradeCount >= 2 &&
              !reconnected.isCompleted) {
            reconnected.complete();
          }
        });

        await reconnected.future.timeout(const Duration(seconds: 5));
        await sub.cancel();
        expect(gateway.wsUpgradeCount, greaterThanOrEqualTo(2));
      } finally {
        await watchdogClient.dispose();
      }
    });
  });
}
