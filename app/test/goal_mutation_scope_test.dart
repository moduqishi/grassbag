import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';

class _Transport implements GbridgeHttpTransport {
  final calls = <({String path, Map args})>[];

  @override
  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
  }) async {
    final arguments = ((body as Map)['payload'] as Map)['args'] as Map;
    calls.add((path: path, args: arguments));
    if ((arguments['ref'] as Map?)?['id'] == 'replaced-A') {
      return {
        'result': {
          'ok': false,
          'error': {'code': 'GOAL_STALE_REVISION', 'message': 'synthetic conflict'},
        },
      };
    }
    return {
      'result': {
        'ok': true,
        'value': {'ref': {'id': 'current-B', 'revision': 3}},
      },
    };
  }

  @override
  dynamic noSuchMethod(Invocation method) => super.noSuchMethod(method);
}

class _UnusedMux implements VanillaDshMuxEngine {
  @override
  dynamic noSuchMethod(Invocation method) => super.noSuchMethod(method);
}

void main() {
  late _Transport transport;
  late VanillaDshAdapter client;
  const b = {'id': 'current-B', 'revision': 3};
  const a = {'id': 'replaced-A', 'revision': 1};

  setUp(() {
    transport = _Transport();
    client = VanillaDshAdapter(
      transport: transport,
      mux: _UnusedMux(),
      normalizer: VanillaDshNormalizer(),
      dshVersion: '0.2.2-rc.5',
    );
  });

  for (final action in ['edit', 'pause', 'resume', 'complete', 'clear']) {
    test('$action without a valid ref never reaches the host', () async {
      for (final payload in <Map<String, dynamic>>[
        {'goalId': 'replaced-A'},
        {'ref': b, 'goalId': 'replaced-A'},
        {'ref': {'id': 'current-B', 'revision': 0}},
        {'ref': {'id': 'current-B', 'revision': '3'}},
      ]) {
        await expectLater(
          client.mutateSessionGoal('fixture-session', action: action, payload: payload),
          throwsA(isA<GbridgeException>()
              .having((e) => e.status, 'status', 409)
              .having((e) => e.code, 'code', 'gbridge/goal_ref_required')),
        );
      }
      expect(transport.calls, isEmpty);
    });

    test('$action forwards the exact stale ref once; it never selects current B', () async {
      await expectLater(
        client.mutateSessionGoal('fixture-session', action: action, payload: {'ref': a}),
        throwsA(isA<GbridgeException>()
            .having((e) => e.status, 'status', 409)
            .having((e) => e.code, 'code', 'GOAL_STALE_REVISION')),
      );
      expect(transport.calls.single.path, '/api/goals/$action');
      expect(transport.calls.single.args['agentId'], 'fixture-session');
      expect(transport.calls.single.args['ref'], a);
    });

    test('$action with current B ref succeeds without a preliminary lookup', () async {
      await client.mutateSessionGoal('fixture-session', action: action, payload: {'ref': b});
      expect(transport.calls.single.path, '/api/goals/$action');
      expect(transport.calls.single.args['ref'], b);
    });
  }

  test('typed creation does not require a ref', () async {
    final receipt = await client.mutateSessionGoal(
      'fixture-session', action: 'create', payload: {'objective': 'Synthetic only'},
    );
    expect(receipt['result']['ref'], b);
    expect(transport.calls.single.path, '/api/goals/create');
  });
}
