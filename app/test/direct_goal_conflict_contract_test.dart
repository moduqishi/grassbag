import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';

import 'support/loopback_http.dart';

const _ref = {'id': 'goal-test-old', 'revision': 2};
const _current = 'goal-test-next';
const _scope = 'fixture-direct-session';
const _same =
    'stale goal ref "goal-test-old" revision 2; current is "goal-test-old" revision 3';
const _replaced =
    'stale goal ref "goal-test-old" revision 2; current is "goal-test-next" revision 1';
const _fixtureCandidate =
    bool.fromEnvironment('VERIFY_DIRECT_CANDIDATE', defaultValue: true);

class _DirectCarrier implements GbridgeHttpTransport {
  _DirectCarrier(this.code, this.message,
      {this.details = const <String, Object?>{}});
  final String code;
  final String message;
  final Map<String, Object?> details;
  final calls = <({String method, String path, Map body})>[];

  @override
  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    bool retryAuth = true,
    int reloadRetryAttempt = 0,
  }) async {
    calls.add((method: method, path: path, body: body as Map));
    return {
      'type': 'server-response',
      'rpcId': body['rpcId'],
      'result': {
        'ok': false,
        'error': {'code': code, 'message': message, 'details': details},
      },
    };
  }

  @override
  dynamic noSuchMethod(Invocation method) => super.noSuchMethod(method);
}

class _NoMux implements VanillaDshMuxEngine {
  @override
  String? get hostHome => null;

  @override
  dynamic noSuchMethod(Invocation method) => super.noSuchMethod(method);
}

VanillaDshAdapter _make(GbridgeHttpTransport carrier) => VanillaDshAdapter(
      transport: carrier,
      mux: _NoMux(),
      normalizer: VanillaDshNormalizer(),
      dshVersion: '0.3.0-rc.3',
    );

Future<GbridgeException> _catch(Future<dynamic> operation) async {
  try {
    await operation;
  } on GbridgeException catch (e) {
    return e;
  }
  throw StateError('the synthetic stale operation never succeeds');
}

void _oneOriginal(_DirectCarrier t, String operation) {
  final call = t.calls.single;
  expect(call.method, 'POST');
  expect(call.path, '/api/goals/$operation');
  expect(call.body['method'], 'goals/$operation');
  final args = (call.body['payload'] as Map)['args'] as Map;
  expect(args['agentId'], _scope);
  expect(args['ref'], _ref);
}

void main() {
  const outcome = _fixtureCandidate ? 'candidate' : 'baseline';
  for (final action in ['edit', 'pause', 'resume', 'complete', 'clear']) {
    for (final type in ['revision', 'replacement']) {
      test('opaque direct RC3 $action $type is a terminal Goal conflict',
          () async {
        final carrier = _DirectCarrier(
            'gateway/internal', type == 'revision' ? _same : _replaced,
            details: type == 'revision'
                ? const {}
                : const {'current': _current, 'text': 'synthetic detail'});
        final client = _make(carrier);
        final e = await _catch(client.mutateSessionGoal(_scope,
            action: action,
            payload: const {'ref': _ref, 'objective': 'only synthetic'}));
        _oneOriginal(carrier, action);
        final appDetail = GrassBagController.formatReadableError(e);
        final appUi = GrassBagController.classifyReadableError(appDetail);
        expect(e.status, _fixtureCandidate ? 409 : 502);
        expect(
            e.code,
            _fixtureCandidate
                ? 'gbridge/goal_revision_conflict'
                : 'gateway/internal');
        expect(appUi.title, _fixtureCandidate ? '目标已变化' : '模型服务暂时繁忙');
        expect(appUi.actionKind, _fixtureCandidate ? isNull : 'retry');
        expect(appDetail.contains(_ref['id'] as String), !_fixtureCandidate);
        expect(appDetail.contains(_current),
            !_fixtureCandidate && type == 'replacement');
        expect(appDetail.contains('synthetic detail'),
            !_fixtureCandidate && type == 'replacement');
        // Sanitized direct conflict presents only the operation name and source code.
        if (_fixtureCandidate) {
          expect(e.details, {
            'endpoint': 'goals/$action',
            'upstreamCode': 'gateway/internal'
          });
        }
        debugPrintSynchronously(
            'DIRECT $outcome $action $type status=${e.status} title=${appUi.title} retry=${appUi.actionKind} one-original-CAS');
      });
    }
  }

  for (final (label, method, message) in [
    ('close text', 'goals/pause', '$_same (not exact)'),
    ('read route', 'goals/get', _replaced),
    ('new Goal without CAS', 'goals/create', _same),
    ('unrelated service', 'models/catalog', _replaced),
    ('normal upstream outage', 'goals/pause', 'temporary upstream failure'),
  ]) {
    test('direct error keeps existing behavior: $label', () async {
      final carrier = _DirectCarrier('gateway/internal', message,
          details: const {'existing': true});
      final e =
          await _catch(_make(carrier).rpc(method, const {'agentId': _scope}));
      expect(e.status, 502);
      expect(e.code, 'gateway/internal');
      expect(e.details, {'existing': true});
      expect(carrier.calls.single.path, '/api/$method');
    });
  }
  test('typed legacy Goal stale semantics remain unchanged', () async {
    final carrier = _DirectCarrier('GOAL_STALE_REVISION', 'legacy conflict',
        details: const {'publicRevision': 3});
    final e = await _catch(_make(carrier).mutateSessionGoal(_scope,
        action: 'clear', payload: const {'ref': _ref}));
    expect(e.status, 409);
    expect(e.code, 'GOAL_STALE_REVISION');
    expect(e.details, {'publicRevision': 3});
    expect(
        GrassBagController.classifyReadableError(
                GrassBagController.formatReadableError(e))
            .actionKind,
        isNull);
    _oneOriginal(carrier, 'clear');
  });
  test('RC3 current Goal absent drives a terminal UI and keeps the domain readable',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final writes = <Map<String, dynamic>>[];
    final methods = <String>[];
    server.listen((request) async {
      final input = jsonDecode(await utf8.decoder.bind(request).join())
          as Map<String, dynamic>;
      final method = input['method'] as String;
      methods.add(method);
      final isRead = method == 'goals/get';
      if (!isRead) writes.add(input);
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'type': 'server-response',
        'rpcId': input['rpcId'],
        'result': isRead
            ? {'ok': true, 'value': null}
            : {
                'ok': false,
                'error': {
                  'code': 'gateway/internal',
                  'message': 'no current goal',
                  'details': {'internalText': 'synthetic private context'},
                }
              },
      }));
      await request.response.close();
    });
    await HttpOverrides.runWithHttpOverrides(() async {
      final transport = GbridgeHttpTransport(HostEndpoint.http(
        baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
      ));
      addTearDown(transport.close);
      final client = _make(transport);
      final ex = await _catch(client.mutateSessionGoal(_scope,
          action: 'clear', payload: const {'ref': _ref}));
      expect(ex.status, 409);
      expect(ex.code, 'gbridge/goal_no_current');
      expect(ex.details, {
        'endpoint': 'goals/clear',
        'upstreamCode': 'gateway/internal',
      });
      final appDetail = GrassBagController.formatReadableError(ex);
      final ui = GrassBagController.classifyReadableError(appDetail);
      expect(ui.title, '当前没有目标');
      expect(ui.actionKind, isNull);
      expect(appDetail, isNot(contains('synthetic private context')));
      expect(client.buildCapabilities().domains['goals']?.ok, isTrue);
      expect(await client.getSessionGoals(_scope), {
        'v': 1, 'goal': null, 'goals': [],
      });
      expect(methods, ['goals/clear', 'goals/get']);
      expect(writes.single['payload'], {'args': {'agentId': _scope, 'ref': _ref}});
    }, LoopbackHttpOverrides());
  });

  for (final (method, args, code, message, status) in [
    ('goals/clear', <String, dynamic>{}, 'gateway/internal', 'no current goal', 502),
    ('goals/clear', <String, dynamic>{'ref': {'id': 'goal-fixture', 'revision': 0}}, 'gateway/internal', 'no current goal', 502),
    ('goals/get', <String, dynamic>{'ref': _ref}, 'gateway/internal', 'no current goal', 502),
    ('goals/create', <String, dynamic>{'ref': _ref}, 'gateway/internal', 'no current goal', 502),
    ('goals/clear', <String, dynamic>{'ref': _ref}, 'gateway/internal', 'no current goal\n', 502),
    ('goals/clear', <String, dynamic>{'ref': _ref}, 'gateway/internal', 'agent is not live', 502),
    ('goals/clear', <String, dynamic>{'ref': _ref}, 'lookup/not-found', 'no current goal', 404),
  ]) {
    test('RC3 no-current classification controls: $method/$code/$message/$args', () async {
      final t = _DirectCarrier(code, message, details: const {'unchanged': true});
      final e = await _catch(_make(t).rpc(method, args));
      expect(e.code, code);
      expect(e.status, status);
      expect(e.details, {'unchanged': true});
      expect(t.calls, hasLength(1));
    });
  }

}
