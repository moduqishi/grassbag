import 'dart:convert';
import 'dart:io';

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  group('WorkspaceSearchModels & GbridgeClient.searchWorkspaceFiles', () {
    test('encodes workspaceId and query parameters cleanly and deserializes full result', () async {
      Uri? capturedUri;
      String? capturedMethod;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        capturedMethod = req.method;
        capturedUri = req.uri;
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'v': 1,
          'ok': true,
          'query': '中文 & [a-z]+',
          'engine': 'rg',
          'truncated': true,
          'durationMs': 18,
          'totalMatches': 2,
          'matches': [
            {
              'path': 'lib/src/client.dart',
              'line': 42,
              'column': 9,
              'text': '  final msg = "中文 & abc";',
              'submatches': [
                {'start': 15, 'end': 23, 'match': '中文 & abc'},
              ],
            },
            {
              'path': 'lib/src/models.dart',
              'line': 100,
              'column': 3,
              'text': '  // 中文 & xyz',
            },
          ],
        }));
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'tok-search',
        ),
      );
      addTearDown(client.dispose);

      final result = await client.searchWorkspaceFiles(
        '/Users/me/my repo',
        query: '中文 & [a-z]+',
        regex: true,
        caseSensitive: true,
        glob: 'lib/**/*.dart',
        maxResults: 50,
        path: 'lib/src',
        sessionId: 'sess-42',
      );

      expect(capturedMethod, 'GET');
      expect(
        capturedUri?.path,
        '/gbridge/v1/workspaces/${Uri.encodeComponent('/Users/me/my repo')}/files/search',
      );
      expect(capturedUri?.queryParameters['q'], '中文 & [a-z]+');
      expect(capturedUri?.queryParameters['regex'], '1');
      expect(capturedUri?.queryParameters['caseSensitive'], '1');
      expect(capturedUri?.queryParameters['glob'], 'lib/**/*.dart');
      expect(capturedUri?.queryParameters['maxResults'], '50');
      expect(capturedUri?.queryParameters['path'], 'lib/src');
      expect(capturedUri?.queryParameters['sessionId'], 'sess-42');

      expect(result.ok, isTrue);
      expect(result.query, '中文 & [a-z]+');
      expect(result.engine, 'rg');
      expect(result.truncated, isTrue);
      expect(result.durationMs, 18);
      expect(result.totalMatches, 2);
      expect(result.matches, hasLength(2));

      final first = result.matches.first;
      expect(first.path, 'lib/src/client.dart');
      expect(first.line, 42);
      expect(first.column, 9);
      expect(first.text, '  final msg = "中文 & abc";');
      expect(first.submatches, hasLength(1));
      expect(first.submatches.first.start, 15);
      expect(first.submatches.first.end, 23);
      expect(first.submatches.first.match, '中文 & abc');

      final second = result.matches.last;
      expect(second.submatches, isEmpty);

      // Lists are unmodifiable and toJson round-trips cleanly
      expect(() => result.matches.add(first), throwsUnsupportedError);
      expect(() => first.submatches.add(first.submatches.first), throwsUnsupportedError);
      final roundTrip = WorkspaceSearchResult.fromJson(result.toJson());
      expect(roundTrip.totalMatches, 2);
      expect(roundTrip.truncated, isTrue);
      expect(roundTrip.matches.first.submatches.first.match, '中文 & abc');
    });

    test('omits optional query flags when unset and defaults truncated to false', () async {
      Map<String, String>? capturedParams;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        capturedParams = req.uri.queryParameters;
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'v': 1,
          'ok': true,
          'query': 'hello',
          'engine': 'node',
          'truncated': false,
          'durationMs': 4,
          'totalMatches': 0,
          'matches': const <Object>[],
        }));
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'tok-default',
        ),
      );
      addTearDown(client.dispose);

      final result = await client.searchWorkspaceFiles('ws-1', query: 'hello');
      expect(capturedParams, equals({'q': 'hello'}));
      expect(result.engine, 'node');
      expect(result.truncated, isFalse);
      expect(result.totalMatches, 0);
      expect(result.matches, isEmpty);
    });

    test('propagates 400 invalid_regex and 403 path_outside_workspace as GbridgeException', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        req.response.headers.contentType = ContentType.json;
        if (req.uri.queryParameters['path'] == '../secret') {
          req.response.statusCode = HttpStatus.forbidden;
          req.response.write(jsonEncode({
            'error': {
              'code': 'gbridge/path_outside_workspace',
              'message': 'requested path escapes workspace root',
              'retryable': false,
            },
          }));
        } else {
          req.response.statusCode = HttpStatus.badRequest;
          req.response.write(jsonEncode({
            'error': {
              'code': 'gbridge/invalid_regex',
              'message': 'invalid regular expression: unterminated character class',
              'retryable': false,
            },
          }));
        }
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          token: 'tok-err',
        ),
      );
      addTearDown(client.dispose);

      await expectLater(
        () => client.searchWorkspaceFiles('ws-1', query: '[unclosed', regex: true),
        throwsA(
          isA<GbridgeException>()
              .having((e) => e.status, 'status', 400)
              .having((e) => e.code, 'code', 'gbridge/invalid_regex'),
        ),
      );

      await expectLater(
        () => client.searchWorkspaceFiles('ws-1', query: 'secret', path: '../secret'),
        throwsA(
          isA<GbridgeException>()
              .having((e) => e.status, 'status', 403)
              .having((e) => e.code, 'code', 'gbridge/path_outside_workspace'),
        ),
      );
    });

    test('throws 501 endpoint_unsupported in vanilla direct mode', () async {
      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:9999'),
          token: 'vanilla-tok',
        ),
      )..enableVanillaDirectMode(dshVersion: '0.2.2-rc.5');
      addTearDown(client.dispose);

      await expectLater(
        () => client.searchWorkspaceFiles('ws-1', query: 'Alpha'),
        throwsA(
          isA<GbridgeException>()
              .having((e) => e.status, 'status', 501)
              .having((e) => e.code, 'code', 'gbridge/endpoint_unsupported'),
        ),
      );
    });
  });
}
