import 'dart:convert';
import 'dart:io';

import 'package:gbridge_client/gbridge_client.dart';
import 'package:test/test.dart';

void main() {
  group('Remote PC Mutations & Plugin Auto-Update Client Tests', () {
    test(
      'VanillaDshAdapter: DSH 0.3.0 invocation-unavailable fallback, defaultOptions excluding auto, permissionPresets/set fallback, and plugin auto-updates',
      () async {
        String selectedDefaultPreset = 'standard';
        String demoPluginVer = '1.0.0';
        final rpcCalls = <String>[];
        final permSetRequests = <Map<String, dynamic>>[];

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((req) async {
          final path = req.uri.path;
          final bodyText = await utf8.decoder.bind(req).join();
          final envelope = bodyText.trim().isEmpty
              ? const <String, dynamic>{}
              : Map<String, dynamic>.from(jsonDecode(bodyText) as Map);
          final payloadMap = envelope['payload'] is Map
              ? Map<String, dynamic>.from(envelope['payload'] as Map)
              : const <String, dynamic>{};
          final args = payloadMap['args'] is Map
              ? Map<String, dynamic>.from(payloadMap['args'] as Map)
              : envelope;

          void sendRaw(int status, Object payload) {
            req.response
              ..statusCode = status
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(payload))
              ..close();
          }

          void sendRpcOk(Object? value) {
            sendRaw(200, {
              'result': {'ok': true, 'value': value},
            });
          }

          void sendRpcErr(String code, String message) {
            sendRaw(200, {
              'result': {
                'ok': false,
                'error': {'code': code, 'message': message},
              },
            });
          }

          if (path.startsWith('/gbridge/v1/')) {
            sendRaw(404, {'error': 'no gbridge installed'});
            return;
          }
          if (path == '/plugins/events') {
            req.response
              ..statusCode = 200
              ..headers.set('content-type', 'text/event-stream')
              ..write('data: {"graph":{"release":{"version":"0.3.0-rc.2"}}}\n\n')
              ..close();
            return;
          }

          if (path.startsWith('/api/')) {
            final ep = path.substring('/api/'.length);
            rpcCalls.add(ep);
            switch (ep) {
              case 'settings/describe':
                sendRpcOk({
                  'writable': true,
                  'namespaces': [
                    {
                      'ns': 'agent-preset-registry',
                      'revision': 2,
                      'writable': true,
                      'value': {'selectedDefault': selectedDefaultPreset},
                    },
                    {
                      'ns': 'permission',
                      'revision': 1,
                      'writable': true,
                      'value': {'defaultPreset': 'workspace-write'},
                    },
                  ],
                });
              case 'settings/update':
                sendRpcErr(
                  'gateway/invocation-unavailable',
                  'settings/update is not registered on DSH 0.3.0',
                );
              case 'settings/mutate':
                final ops = args['ops'] as List? ?? const [];
                for (final op in ops) {
                  if (op is Map &&
                      args['ns'] == 'agent-preset-registry' &&
                      op['op'] == 'set' &&
                      (op['path'] as List?)?.firstOrNull == 'selectedDefault') {
                    selectedDefaultPreset = op['value'].toString();
                  }
                }
                sendRpcOk({
                  'revision': 3,
                  'value': {'selectedDefault': selectedDefaultPreset},
                });
              case 'agentPresets/list':
                sendRpcOk({
                  'presets': [
                    {'id': 'standard', 'name': 'Standard', 'enabled': true},
                    {'id': 'minimal', 'name': 'Minimal', 'enabled': true},
                  ],
                });
              case 'permissionPresets/catalog':
                sendRpcOk({
                  'defaultPreset': 'workspace-write',
                  'options': [
                    {'value': 'read-only', 'name': '只读'},
                    {'value': 'workspace-write', 'name': '工作区读写'},
                    {'value': 'auto', 'name': '自动'},
                  ],
                  'defaultOptions': [
                    {'value': 'read-only', 'name': '只读'},
                    {'value': 'workspace-write', 'name': '工作区读写'},
                  ],
                });
              case 'commands/execute':
                final line = args['line']?.toString() ?? '';
                if (line.startsWith('/plan') || line.startsWith('/permission')) {
                  sendRpcOk(null);
                } else {
                  sendRpcOk({'kind': 'success', 'text': 'ok'});
                }
              case 'permissionPresets/set':
                permSetRequests.add(Map<String, dynamic>.from(args['request'] as Map));
                sendRpcOk({'currentValue': (args['request'] as Map)['preset']});
              case 'schedule/delete':
                sendRpcErr(
                  'gateway/invocation-unavailable',
                  'schedule/delete is not registered on DSH 0.3.0',
                );
              case 'schedule/edit':
                sendRpcOk({
                  'ok': true,
                  'action': (args['request'] as Map?)?['action'],
                });
              case 'pluginManager/listBundles':
                sendRpcOk([
                  {
                    'name': 'dsh-plugin-demo',
                    'version': demoPluginVer,
                    'installed': true,
                    'enabled': true,
                    'availability': 'profile',
                    'update': 'registry',
                  },
                ]);
              case 'pluginManager/listVersions':
                sendRpcOk({
                  'installed': demoPluginVer,
                  'versions': [
                    {'version': '2.0.0-beta.1', 'prerelease': true, 'bundle': true},
                    {'version': '1.4.0', 'prerelease': false, 'bundle': true},
                  ],
                });
              case 'pluginManager/updateBundle':
                demoPluginVer = args['version'].toString();
                sendRpcOk({'application': 'applied'});
              default:
                sendRpcOk(const <String, dynamic>{});
            }
            return;
          }

          sendRaw(404, {'error': 'not found'});
        });

        final client = GbridgeClient(
          HostEndpoint.http(baseUri: Uri.parse('http://127.0.0.1:${server.port}')),
        );
        addTearDown(client.dispose);
        client.enableVanillaDirectMode(dshVersion: '0.3.0-rc.2');

        // 1. Settings manifest excludes 'auto' from permission.defaultPreset
        final manifest = await client.getSettingsManifest();
        final defPerms = (manifest['dynamicOptions'] as Map)['permission.defaultPreset'] as List;
        expect(defPerms.any((o) => (o as Map)['value'] == 'auto'), isFalse);

        // 2. selectPreset writes selectedDefault via settings/mutate fallback and listPresets marks isDefault
        await client.selectPreset({'agentPreset': 'minimal'});
        final presetsResp = await client.listPresets();
        expect(presetsResp['selectedDefault'], 'minimal');
        final presetsList = presetsResp['presets'] as List;
        final minimalItem =
            presetsList.cast<Map>().firstWhere((p) => p['id'] == 'minimal');
        expect(minimalItem['isDefault'], isTrue);

        // 3. setSessionPermission falls back to permissionPresets/set when commands/execute returns null
        final permReceipt = await client.setSessionPermission('sess-direct-1', 'auto');
        expect(permReceipt['ok'], isTrue);
        expect(permReceipt['preset'], 'auto');
        expect(permSetRequests, [
          {'sessionId': 'sess-direct-1', 'preset': 'auto'},
        ]);

        // 4. executeSlashCommand detects unmatched `/plan`
        final planRes = await client.executeSlashCommand('sess-direct-1', command: '/plan');
        expect(planRes['ok'], isFalse);
        expect(planRes['unmatched'], isTrue);

        // 5. deleteSchedule recovers from gateway/invocation-unavailable via schedule/edit delete
        final delRes = await client.deleteSchedule('sched-42');
        expect(delRes['ok'], isTrue);
        expect(rpcCalls.contains('schedule/edit'), isTrue);

        // 6. Direct-mode plugin auto-update status & apply skips beta prerelease and updates to 1.4.0
        final upStatus = await client.getPluginAutoUpdateStatus(check: true);
        expect(upStatus['totalUpdatesAvailable'], 1);
        final applied = await client.applyPluginAutoUpdates(target: 'plugins');
        expect(applied['ok'], isTrue);
        expect(demoPluginVer, '1.4.0');
      },
    );
  });
}
