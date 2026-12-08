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

    test('VanillaDshAdapter hides ephemeral sessions from list/search and scrubs archivedSessionIds on delete', () async {
      final rpcCalls = <String>[];
      Map<String, dynamic>? createReq;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final path = req.uri.path;
        req.response.headers.contentType = ContentType.json;
        if (path.startsWith('/api/')) {
          final ep = path.substring('/api/'.length);
          rpcCalls.add(ep);
          final raw = await utf8.decoder.bind(req).join();
          final body = raw.isNotEmpty ? (jsonDecode(raw) as Map<String, dynamic>) : <String, dynamic>{};
          final args = ((body['payload'] as Map<String, dynamic>?)?['args'] as Map<String, dynamic>?) ?? body;
          void replyRpc(Object? val) {
            req.response.write(jsonEncode({
              'result': {'ok': true, 'value': val},
            }));
          }

          if (ep == 'session/create') {
            createReq = (args['request'] as Map<String, dynamic>?) ?? args;
            replyRpc({'sessionId': 'vanilla-ephem-1'});
          } else if (ep == 'session/list') {
            replyRpc([
              {'sessionId': 'normal-1', 'title': 'Normal Chat'},
              {'sessionId': 'vanilla-ephem-1', 'title': 'Hidden Ephemeral'},
            ]);
          } else if (ep == 'session/search') {
            replyRpc({
              'items': [
                {'sessionId': 'normal-1', 'title': 'Normal Chat'},
                {'sessionId': 'vanilla-ephem-1', 'title': 'Hidden Ephemeral'},
              ],
            });
          } else if (ep == 'session/delete') {
            req.response.statusCode = 404;
            req.response.write(jsonEncode({'error': 'not mounted'}));
          } else {
            replyRpc({'ok': true});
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

      final created = await client.createSession(
        workspaceId: 'ws-ignored',
        cwd: '/Users/test/ignored',
        title: 'Ignored Title',
        ephemeral: true,
      );
      expect(created.id, 'vanilla-ephem-1');
      expect(created.ephemeral, isTrue);
      expect(createReq, isNotNull);
      expect(createReq!.containsKey('workspaceId'), isFalse);
      expect(createReq!.containsKey('cwd'), isFalse);
      expect(rpcCalls.contains('session/rename'), isFalse);

      final sessions = await client.listSessions(includeArchived: true);
      expect(sessions.map((s) => s.id), ['normal-1']);

      final hits = await client.searchSessions('Chat');
      expect(hits.map((h) => h['sessionId']), ['normal-1']);

      await client.deleteSession('vanilla-ephem-1', ephemeral: true);
      expect(rpcCalls, contains('workspace/archiveSession'));
      expect(rpcCalls, contains('workspace/unarchiveSession'));
    });
  });
}
