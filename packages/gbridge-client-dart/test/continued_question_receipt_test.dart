import 'dart:convert';
import 'dart:io';

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  for (final direct in [true, false]) {
    test('late answers need a positive receipt, direct=$direct', () async {
      final pending = <Object?>[
        true,
        false,
        null,
        'true',
        {'ok': true}
      ];
      final replies = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
        final args = direct ? body['payload']['args'] as Map : body;
        expect(args[direct ? 'agentId' : 'sessionId'], 'ordinary');
        expect(args['callId'], 'call-A');
        expect(
            args[direct ? 'answer' : 'answers']['answers'][0]['id'], 'topic');
        replies.add(req.uri.path);
        final result = pending.removeAt(0);
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(direct
            ? {
                'type': 'server-response',
                'rpcId': body['rpcId'],
                'result': {'ok': true, 'value': result},
              }
            : {
                // The earlier bridge incorrectly wrapped even false as settled.
                'id': 'event-A',
                'settled': true,
                'continuedAnswer': true,
                'result': result,
              }));
        await req.response.close();
      });
      final client = GbridgeClient(
        HostEndpoint.http(
            baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        autoReconnect: false,
      );
      addTearDown(client.dispose);
      if (direct) client.enableVanillaDirectMode(dshVersion: 'fixture');
      Future<Map<String, dynamic>> submit() => client.respondInteraction(
            'event-A',
            sessionId: 'ordinary',
            callId: 'call-A',
            answers: const {
              'answers': [
                {
                  'id': 'topic',
                  'selected': ['Books']
                },
              ],
            },
          );
      expect((await submit())['settled'], true);
      await expectLater(
          submit(),
          throwsA(isA<GbridgeException>()
              .having((e) => e.status, 'status', 404)
              .having((e) => e.code, 'code', 'interactions/not_found')));
      for (var i = 0; i < 3; i++) {
        await expectLater(
            submit(),
            throwsA(isA<GbridgeException>()
                .having((e) => e.status, 'status', 502)
                .having((e) => e.code, 'code', 'interactions/unconfirmed')));
      }
      expect(pending, isEmpty);
      expect(
          replies,
          List.filled(
              5,
              direct
                  ? '/api/userQuestions/answer'
                  : '/gbridge/v1/interactions/event-A/respond'));
    });
  }
}
