import 'dart:convert';
import 'dart:io';

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  group('Ephemeral / Temporary Chat SDK protocol', () {
    test('GbridgeClient passes ephemeral=true on POST /sessions and DELETE /sessions/:id?ephemeral=true', () async {
      Map<String, dynamic>? capturedCreateBody;
      Uri? capturedDeleteUri;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        req.response.headers.contentType = ContentType.json;
        if (req.method == 'POST' && req.uri.path == '/gbridge/v1/sessions') {
          final raw = await utf8.decoder.bind(req).join();
          capturedCreateBody = jsonDecode(raw) as Map<String, dynamic>;
          req.response.statusCode = 201;
          req.response.write(
            jsonEncode({
              'v': 1,
              'session': {
                'sessionId': 'ephem-sid-1',
                'cwd': '/tmp/grassbag-ephemeral/ephem-12345678',
                'ephemeral': true,
              },
            }),
          );
          await req.response.close();
          return;
        }
        if (req.method == 'DELETE' && req.uri.path == '/gbridge/v1/sessions/ephem-sid-1') {
          capturedDeleteUri = req.uri;
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'v': 1, 'deleted': true, 'ephemeral': true}));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'tok',
        ),
        autoReconnect: false,
      );
      addTearDown(client.dispose);

      final created = await client.createSession(
        workspaceId: 'ws-should-be-omitted',
        cwd: '/Users/test/project-should-be-omitted',
        title: 'Title Should Be Omitted',
        presetId: 'standard',
        ephemeral: true,
      );

      expect(created.id, 'ephem-sid-1');
      expect(created.ephemeral, isTrue);
      expect(created.cwd, '/tmp/grassbag-ephemeral/ephem-12345678');
      expect(capturedCreateBody, isNotNull);
      expect(capturedCreateBody!['ephemeral'], isTrue);
      expect(capturedCreateBody!.containsKey('workspaceId'), isFalse);
      expect(capturedCreateBody!.containsKey('cwd'), isFalse);
      expect(capturedCreateBody!.containsKey('title'), isFalse);

      final del = await client.deleteSession('ephem-sid-1', ephemeral: true);
      expect(del['ephemeral'], isTrue);
      expect(capturedDeleteUri, isNotNull);
      expect(capturedDeleteUri!.queryParameters['ephemeral'], 'true');
    });

    test('Stop does not mutate the inbox and never forwards a temporary lease in vanilla mode', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final calls = <(Uri, Map<String, dynamic>)>[];
      server.listen((req) async {
        expect(req.method, 'POST');
        final raw = await utf8.decoder.bind(req).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        calls.add((req.uri, body));
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'result': req.uri.path.startsWith('/api/')
              ? {'ok': true, 'value': {'accepted': true}}
              : {'accepted': true},
        }));
        await req.response.close();
      });
      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}'), token: 'tok'),
        autoReconnect: false,
      );
      addTearDown(client.dispose);
      final rejected = throwsA(same(GbridgeException.ephemeralUnsupported));
      await expectLater(client.cancelSession('temp', ephemeral: true), rejected);
      await expectLater(client.cancelSession('new', ephemeralLease: 'not-this-host'), rejected);
      await expectLater(client.cancelSession('temp', ephemeral: true, ephemeralLease: 'token',
          clearQueue: true), rejected);
      expect(calls, isEmpty);
      await client.cancelSession('ordinary');
      await client.cancelSession('temp', ephemeral: true, ephemeralLease: 'lease');
      expect(calls.first.$1.toString(), '/gbridge/v1/sessions/ordinary/cancel');
      expect(calls.first.$2, isEmpty);
      expect(calls[1].$1.toString(), '/gbridge/v1/sessions/temp/cancel?ephemeral=true');
      expect(calls[1].$2, {'ephemeralLease': 'lease'});
      client.enableVanillaDirectMode(dshVersion: '0.2.2-rc.5');
      await expectLater(client.cancelSession('temp', ephemeral: true, ephemeralLease: 'lease'), rejected);
      final response = await client.cancelSession('ordinary');
      expect(response['result'], {'accepted': true});
      expect(calls, hasLength(3));
      expect(calls.last.$1.path, '/api/session/cancel');
      final payload = calls.last.$2['payload'] as Map?;
      expect(payload?['args'] ?? calls.last.$2, {'request': {'sessionId': 'ordinary'}});
    });

    test('Malformed or missing queue is unknown, not a confirmed empty inbox', () {
      for (final raw in [null, '[]', [null], [13]]) {
        expect(TurnsPage.fromJson({'queue': raw}).queue, isNull);
      }
      expect(TurnsPage.fromJson({'queue': []}).queue, isEmpty);
    });

    test('Vanilla direct and bootstrap reject temporary sessions before any RPC', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final calls = <String>[];
      server.listen((req) async {
        calls.add(req.uri.path);
        req.response.statusCode = 501;
        await req.response.close();
      });
      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}'), token: 'tok'),
        autoReconnect: false,
      )..enableVanillaDirectMode(dshVersion: '0.2.2-rc.5');
      addTearDown(client.dispose);
      final rejected = throwsA(same(GbridgeException.ephemeralUnsupported));
      await expectLater(client.createSession(ephemeral: true), rejected);
      await expectLater(client.bootstrap.createVanillaSession(ephemeral: true), rejected);
      expect(calls, isEmpty);
    });

    test('Rejects legacy and contradictory scratch acknowledgements without deleting ordinary sessions', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final responses = [
        {'sessionId': 'normal'},
        {'sessionId': 'normal', 'ephemeral': true, 'cwd': '/project'},
        {'ephemeral': true, 'cwd': '/tmp/ephem-valid'},
        {'sessionId': 'normal', 'ephemeral': true, 'cwd': '/tmp/ephem-valid', 'workspaceId': 'ws'},
        {'sessionId': 'not/a/path', 'ephemeral': true, 'cwd': '/tmp/ephem-valid'},
      ];
      var i = 0;
      server.listen((req) async {
        expect(req.method, 'POST');
        expect(req.uri.path, '/gbridge/v1/sessions');
        await req.drain<void>();
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'session': responses[i++]}));
        await req.response.close();
      });
      final client = GbridgeClient(
        HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}'), token: 'tok'),
        autoReconnect: false,
      );
      addTearDown(client.dispose);
      for (final _ in responses) {
        await expectLater(client.createSession(ephemeral: true),
            throwsA(same(GbridgeException.ephemeralUnsupported)));
      }
      expect(i, responses.length);
    });

    test('VanillaDshAdapter getSessionTurns self-heals required throughSeq when strict DSH host rejects omitted throughSeq', () async {
      final pageRequests = <Map<String, dynamic>>[];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final path = req.uri.path;
        req.response.headers.contentType = ContentType.json;
        if (path.startsWith('/api/')) {
          final ep = path.substring('/api/'.length);
          final raw = await utf8.decoder.bind(req).join();
          final body = raw.isNotEmpty ? (jsonDecode(raw) as Map<String, dynamic>) : <String, dynamic>{};
          final args = ((body['payload'] as Map<String, dynamic>?)?['args'] as Map<String, dynamic>?) ?? body;
          final innerReq = (args['request'] as Map<String, dynamic>?) ?? args;

          if (ep == 'session/projections') {
            req.response.write(jsonEncode({
              'result': {
                'ok': true,
                'value': {'asOfSeq': 7, 'values': <String, dynamic>{}},
              },
            }));
          } else if (ep == 'session/page') {
            pageRequests.add(Map<String, dynamic>.from(innerReq));
            if (!innerReq.containsKey('throughSeq')) {
              req.response.write(jsonEncode({
                'result': {
                  'ok': false,
                  'error': {
                    'code': 'gateway/input-invalid',
                    'message': 'wire field "request" failed boundary validation',
                  },
                },
              }));
            } else {
              req.response.write(jsonEncode({
                'result': {
                  'ok': true,
                  'value': {'records': <dynamic>[], 'hasMore': false},
                },
              }));
            }
          } else {
            req.response.write(jsonEncode({
              'result': {'ok': true, 'value': <String, dynamic>{}},
            }));
          }
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'tok',
        ),
        autoReconnect: false,
      )..enableVanillaDirectMode(dshVersion: '0.2.2-rc.5');
      addTearDown(client.dispose);

      final page = await client.getSessionTurns('ephem-sid-strict');
      expect(page.turns, isEmpty);
      expect(pageRequests.length, 2);
      expect(pageRequests.first.containsKey('throughSeq'), isFalse);
      expect(pageRequests.last['throughSeq'], 7);
    });

    test('TurnStreamReducer handles turn.error and assistant-stream/error cleanly without stranding running tools', () {
      final reducer = TurnStreamReducer();
      expect(
        reducer.apply(
          StreamFrame.fromJson({
            'op': 'event',
            'channel': 'session:s1',
            'type': 'turn.start',
            'data': {'turnId': 't-err-1', 'eventSeq': 1},
          }),
        ),
        isTrue,
      );
      reducer.apply(
        StreamFrame.fromJson({
          'op': 'event',
          'channel': 'session:s1',
          'type': 'tool.call',
          'data': {'turnId': 't-err-1', 'callId': 'c-1', 'name': 'bash', 'eventSeq': 2},
        }),
      );
      expect(
        reducer.apply(
          StreamFrame.fromJson({
            'op': 'event',
            'channel': 'session:s1',
            'type': 'turn.delta',
            'data': {
              'turnId': 't-err-1',
              'eventSeq': 3,
              'chunks': [
                {
                  'type': 'assistant-stream/error',
                  'error': {'code': 'rate_limit', 'message': 'Too many requests'},
                },
              ],
            },
          }),
        ),
        isTrue,
      );
      expect(reducer.turns.single.errorCode, 'rate_limit');
      expect(reducer.turns.single.errorMessage, 'Too many requests');

      expect(
        reducer.apply(
          StreamFrame.fromJson({
            'op': 'event',
            'channel': 'session:s1',
            'type': 'turn.error',
            'data': {
              'turnId': 't-err-1',
              'eventSeq': 4,
              'code': 'rate_limit',
              'message': 'Too many requests',
            },
          }),
        ),
        isTrue,
      );
      final settled = reducer.turns.single;
      expect(settled.status, 'error');
      final tool = settled.steps.whereType<ToolStep>().single;
      expect(tool.status, 'error');
      final notices = settled.steps.whereType<NoticeStep>().toList();
      expect(notices.length, 1);
      expect(notices.single.text, '[rate_limit] Too many requests');
    });

    test('VanillaDshAdapter persistent deleteSession keeps session archived on stock dsh web and hides via tombstone', () async {
      final rpcCalls = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final path = req.uri.path;
        req.response.headers.contentType = ContentType.json;
        if (path.startsWith('/api/')) {
          final ep = path.substring('/api/'.length);
          rpcCalls.add(ep);
          if (ep == 'session/delete') {
            req.response.statusCode = 404;
            req.response.write(jsonEncode({'error': 'not mounted'}));
          } else if (ep == 'session/list') {
            req.response.write(jsonEncode({
              'result': {
                'ok': true,
                'value': {
                  'items': [
                    {'sessionId': 'pers-del-1', 'title': 'Deleted Chat', 'archived': true},
                    {'sessionId': 'pers-keep-2', 'title': 'Kept Chat'},
                  ],
                },
              },
            }));
          } else if (ep == 'session/search') {
            req.response.write(jsonEncode({
              'result': {
                'ok': true,
                'value': {
                  'items': [
                    {'sessionId': 'pers-del-1', 'title': 'Deleted Chat'},
                    {'sessionId': 'pers-keep-2', 'title': 'Kept Chat'},
                  ],
                },
              },
            }));
          } else {
            req.response.write(jsonEncode({
              'result': {'ok': true, 'value': <String, dynamic>{}},
            }));
          }
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'tok',
        ),
        autoReconnect: false,
      )..enableVanillaDirectMode(dshVersion: '0.2.2-rc.5');
      addTearDown(client.dispose);

      await client.deleteSession('pers-del-1', ephemeral: false);
      expect(rpcCalls, contains('workspace/archiveSession'));
      expect(rpcCalls, isNot(contains('workspace/unarchiveSession')));

      final allIncludingArchived = await client.listSessions(includeArchived: true);
      expect(allIncludingArchived.map((s) => s.id), ['pers-keep-2']);

      final searchHits = await client.searchSessions('Chat');
      expect(searchHits.map((h) => h['sessionId']), ['pers-keep-2']);
    });
  });
}
