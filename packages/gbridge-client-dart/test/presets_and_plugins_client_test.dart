import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  test('GbridgeClient bridge-mode preset CRUD, plugin detail/versions/market, and nav web-ticket', () async {
    final requests = <({String method, String path, Map<String, String> query, String body})>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final rawBody = await utf8.decoder.bind(req).join();
      requests.add((
        method: req.method,
        path: req.uri.path,
        query: req.uri.queryParameters,
        body: rawBody,
      ));
      if (req.uri.path.endsWith('/presets/lcs/export')) {
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType('application', 'zip');
        req.response.add([0x50, 0x4b, 0x03, 0x04]);
        await req.response.close();
        return;
      }
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      if (req.uri.path.endsWith('/web-ticket')) {
        req.response.write(jsonEncode({
          'v': 1,
          'ticket': 'tk-1',
          'expiresAt': 9999999999,
          'authenticatedUrl': 'http://127.0.0.1:3080/#gb-nav=panel:dshmarket',
        }));
      } else {
        req.response.write(jsonEncode({'v': 1, 'ok': true}));
      }
      await req.response.close();
    });

    final client = GbridgeClient(
      HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
    );
    try {
      await client.readPreset('lcs');
      await client.importPreset({'filename': 'xiaomajiang-preset.zip', 'dataBase64': 'UEsDBA=='});
      await client.createPreset({'id': 'coder', 'name': '编码专家'});
      await client.updatePreset('coder', {'name': '编码专家 v2'});
      await client.deletePreset('coder');
      final zipBytes = await client.exportPresetZip('lcs');
      expect(zipBytes, equals([0x50, 0x4b, 0x03, 0x04]));

      await client.readPluginBundleDetail('@mars-sea/dsh-commandcode-provider', refresh: true);
      await client.listPluginVersions('@mars-sea/dsh-commandcode-provider');
      await client.setPluginMarketIndexes(['https://market.example.com/index.json']);
      await client.readPluginMarketDetail({'name': 'dshmarket'});
      await client.listPluginClientModules();

      final ticket = await client.createWebTicket(navKind: 'panel', navTarget: 'dshmarket');
      expect(ticket.authenticatedUrl, contains('#gb-nav=panel:dshmarket'));

      expect(requests.any((r) => r.method == 'GET' && r.path == '/gbridge/v1/presets/lcs'), isTrue);
      expect(requests.any((r) => r.method == 'POST' && r.path == '/gbridge/v1/presets/import'), isTrue);
      expect(requests.any((r) => r.method == 'PUT' && r.path == '/gbridge/v1/presets/coder'), isTrue);
      expect(requests.any((r) => r.method == 'DELETE' && r.path == '/gbridge/v1/presets/coder'), isTrue);
      expect(
        requests.any((r) =>
            r.method == 'GET' &&
            r.path == '/gbridge/v1/plugins/bundle-detail' &&
            r.query['name'] == '@mars-sea/dsh-commandcode-provider' &&
            r.query['refresh'] == '1'),
        isTrue,
      );
      expect(
        requests.any((r) =>
            r.method == 'PUT' && r.path == '/gbridge/v1/plugins/market/indexes'),
        isTrue,
      );
      final ticketReq = requests.firstWhere((r) => r.path == '/gbridge/v1/web-ticket');
      final ticketBody = jsonDecode(ticketReq.body) as Map<String, dynamic>;
      expect(ticketBody['navKind'], 'panel');
      expect(ticketBody['navTarget'], 'dshmarket');
    } finally {
      await client.dispose();
      await server.close(force: true);
    }
  });

  test('VanillaDshAdapter direct-mode dynamicCordisAction never deletes on start/run and encodes nav fragment', () async {
    final rpcLog = <({String endpoint, Map<String, dynamic> args})>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path;
      if (path.startsWith('/api/')) {
        final ep = path.substring('/api/'.length);
        final raw = await utf8.decoder.bind(req).join();
        final envelope = raw.isNotEmpty ? Map<String, dynamic>.from(jsonDecode(raw) as Map) : <String, dynamic>{};
        final payload = envelope['payload'] is Map ? envelope['payload'] as Map : const <String, dynamic>{};
        final args = payload['args'] is Map ? Map<String, dynamic>.from(payload['args'] as Map) : <String, dynamic>{};
        rpcLog.add((endpoint: ep, args: args));
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        dynamic value = {'ok': true};
        if (ep == 'pluginMarket/listIndexes') {
          value = [
            {'url': 'https://market.example.com/index.json'}
          ];
        } else if (ep == 'pluginMarket/search') {
          value = {
            'entries': [
              {'name': 'dshmarket', 'defaultVersion': '1.0.0'}
            ]
          };
        }
        req.response.write(jsonEncode({
          'result': {'ok': true, 'value': value},
        }));
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    final ep = HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}'), token: 'tok');
    final transport = GbridgeHttpTransport(ep);
    final dummyMux = VanillaDshMuxEngine(
      normalizer: VanillaDshNormalizer(),
      autoReconnect: false,
      openSocket: (_) => Completer<GbridgeRawWebSocket>().future,
    );
    final adapter = VanillaDshAdapter(
      transport: transport,
      mux: dummyMux,
      normalizer: VanillaDshNormalizer(),
      dshVersion: '0.2.2-rc.5',
    );
    try {
      await adapter.dynamicCordisAction('mod-1', 'start', agentId: 'a1');
      await adapter.dynamicCordisAction('mod-1', 'run', agentId: 'a1');
      await adapter.dynamicCordisAction('mod-1', 'stop', agentId: 'a1');
      expect(
        rpcLog.where((c) => c.endpoint == 'dynamicCordisRunner/runHostHalf').length,
        equals(2),
      );
      expect(
        rpcLog.where((c) => c.endpoint == 'dynamicCordisRunner/undefineFromPanel').length,
        equals(0),
      );

      final searchRes = await adapter.searchPluginMarket({'query': 'market'});
      final inner = searchRes['result'] as Map<String, dynamic>;
      expect((inner['entries'] as List).length, equals(1));

      final ticket = await adapter.createWebTicket(navKind: 'plugin', navTarget: 'dshmarket');
      expect(ticket.authenticatedUrl, contains('#gb-nav=plugin:dshmarket'));
    } finally {
      dummyMux.dispose();
      transport.close();
      await server.close(force: true);
    }
  });
}
