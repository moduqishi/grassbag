import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui/common/live_port_proxy_io.dart';

import 'support/loopback_http.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  tearDown(() {
    GrassBagController.allowLoopbackRemoteForTest = false;
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('Remote PC Connection, Model Catalog & Feature Parity Audit Regression Tests', () {
    setUp(() {
      final prev = HttpOverrides.current;
      HttpOverrides.global = LoopbackHttpOverrides();
      addTearDown(() => HttpOverrides.global = prev);
    });

    test(
        'remote connect recovers when /bootstrap returns empty catalog.groups, hydrates plugin/customProviders, and protects built-in modelOverrides',
        () async {
      GrassBagController.allowLoopbackRemoteForTest = true;

      var modelsEndpointHits = 0;
      Map<String, dynamic>? lastPatchedSettings;
      Map<String, dynamic>? lastCreatedSchedule;
      Map<String, dynamic>? lastTranscribedPayload;
      var oauthCallbackRelayed = false;

      var storedPiAiValue = <String, dynamic>{
        'providers': {
          'openai': {
            'apiKeyEnv': 'OPENAI_API_KEY',
          },
        },
        'customProviders': [
          {
            'id': 'my-custom-relay',
            'displayName': 'My Custom Relay',
            'api': 'openai-completions',
            'baseURL': 'https://relay.example.com/v1',
            'models': [
              {'id': 'deepseek-r1', 'name': 'DeepSeek R1'},
            ],
          },
        ],
      };

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.add(jsonEncode({
            'op': 'welcome',
            'bootId': 'boot-remote-pc-1',
            'currentSeq': 1,
            'resumed': false,
            'heartbeatMs': 20000,
            'pendingInteractions': const [],
          }));
          ws.listen((_) {}, onDone: () {});
          return;
        }

        Future<Map<String, dynamic>> readJson() async {
          final text = await utf8.decoder.bind(req).join();
          if (text.trim().isEmpty) return const <String, dynamic>{};
          return Map<String, dynamic>.from(jsonDecode(text) as Map);
        }

        void replyJson(Map<String, dynamic> data, {int status = 200}) {
          req.response
            ..statusCode = status
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(data))
            ..close();
        }

        if (path == '/gbridge/v1/capabilities') {
          replyJson({
            'v': 1,
            'bridgeVersion': '0.2.2',
            'dshVersion': '0.2.2-rc.5',
            'bootId': 'boot-remote-pc-1',
            'bridgeMode': 'lan',
            'host': {
              'name': 'DesktopMac',
              'platform': 'darwin',
              'arch': 'arm64',
              'isLocalAndroid': false,
              'timeZone': 'America/Los_Angeles',
            },
            'transport': {
              'wsPath': '/gbridge/v1/stream',
              'coalesceMs': 16,
              'replayCapacity': 2000,
            },
            'domains': {
              'chat': {'ok': true, 'features': ['streaming', 'turns']},
              'settings': {'ok': true, 'features': ['models', 'schema']},
              'workspaces': {'ok': true, 'features': ['list']},
              'webTicket': {'ok': true, 'features': ['ticket']},
            },
            'endpointsCount': 60,
          });
          return;
        }
        if (path == '/gbridge/v1/bootstrap') {
          // Reproduce the exact bug: /bootstrap claims `modelsOk: true` with empty `groups: []`!
          replyJson({
            'v': 1,
            'sessionsOk': true,
            'sessions': const [],
            'workspacesOk': true,
            'workspaces': [
              {
                'id': 'ws-root-stale',
                'path': '/root/workspace',
                'name': 'stale',
                'explicit': true,
              },
            ],
            'modelsOk': true,
            'models': {
              'v': 1,
              'catalog': {'groups': const [], 'routableProviders': const []},
              'providers': [
                {'id': 'openai', 'displayName': 'OpenAI'},
              ],
              'configurable': [
                {'id': 'openai', 'displayName': 'OpenAI', 'settingsNs': 'llm-pi-ai'},
              ],
            },
            'account': {
              'v': 1,
              'fast': true,
              'state': {'status': oauthCallbackRelayed ? 'signed-in' : 'signed-out'},
            },
          });
          return;
        }
        if (path == '/gbridge/v1/models') {
          modelsEndpointHits++;
          replyJson({
            'v': 1,
            'catalog': {
              'groups': [
                {
                  'id': 'zcode-start-plan',
                  'name': 'ZCode Start Plan',
                  'models': [
                    {'id': 'claude-sonnet-4-5', 'name': 'Claude Sonnet 4.5'},
                  ],
                },
                {
                  'id': 'openai',
                  'name': 'OpenAI',
                  'models': [
                    {'id': 'gpt-4.1', 'name': 'GPT-4.1', 'contextWindow': 1047576},
                    {'id': 'gpt-4o', 'name': 'GPT-4o', 'contextWindow': 128000},
                  ],
                },
              ],
              'routableProviders': ['zcode-start-plan', 'openai', 'my-custom-relay'],
              'default': {'provider': 'zcode-start-plan', 'model': 'claude-sonnet-4-5'},
            },
            'providers': [
              {'id': 'zcode-start-plan', 'displayName': 'ZCode Start Plan'},
              {'id': 'openai', 'displayName': 'OpenAI'},
            ],
            'configurable': [
              {'id': 'openai', 'displayName': 'OpenAI', 'settingsNs': 'llm-pi-ai'},
            ],
          });
          return;
        }
        if (path == '/gbridge/v1/sessions') {
          replyJson({'v': 1, 'sessions': const []});
          return;
        }
        if (path == '/gbridge/v1/workspaces') {
          replyJson({
            'v': 1,
            'workspaces': [
              {'id': 'ws-stale', 'path': '/root/workspace', 'name': 'stale', 'explicit': true},
            ],
          });
          return;
        }
        if (path == '/gbridge/v1/providers') {
          replyJson({
            'v': 1,
            'providers': [
              {'id': 'zcode-start-plan', 'displayName': 'ZCode Start Plan'},
              {'id': 'openai', 'displayName': 'OpenAI'},
            ],
            'configurable': [
              {'id': 'openai', 'displayName': 'OpenAI', 'settingsNs': 'llm-pi-ai'},
            ],
          });
          return;
        }
        if (path == '/gbridge/v1/credentials') {
          replyJson({
            'v': 1,
            'credentials': {
              'OPENAI_API_KEY': {'present': true, 'masked': 'sk-***'},
            },
          });
          return;
        }
        if (path == '/gbridge/v1/settings/schema') {
          replyJson({
            'v': 1,
            'description': {
              'namespaces': [
                {
                  'ns': 'llm-pi-ai',
                  'revision': 1,
                  'schema': {'type': 'object'},
                  'value': storedPiAiValue,
                },
                {
                  'ns': 'zcode-startplan',
                  'revision': 1,
                  'schema': {'type': 'object'},
                  'value': {'enabled': true},
                },
              ],
            },
          });
          return;
        }
        if (path == '/gbridge/v1/settings' && req.method == 'PATCH') {
          final body = await readJson();
          lastPatchedSettings = body;
          final updated = body['section'] ?? body['patch'];
          if (body['ns'] == 'llm-pi-ai' && updated is Map) {
            storedPiAiValue = Map<String, dynamic>.from(updated);
          }
          replyJson({
            'v': 1,
            'ok': true,
            'result': {'revision': 2, 'value': storedPiAiValue},
          });
          return;
        }
        if (path == '/gbridge/v1/account/completeCallback' && req.method == 'POST') {
          final body = await readJson();
          oauthCallbackRelayed = body['callbackUrl'].toString().contains('127.0.0.1');
          replyJson({
            'v': 1,
            'ok': true,
            'account': {
              'v': 1,
              'state': {'status': 'signed-in'},
            },
          });
          return;
        }
        if (path == '/gbridge/v1/account') {
          replyJson({
            'v': 1,
            'state': {'status': oauthCallbackRelayed ? 'signed-in' : 'signed-out'},
          });
          return;
        }
        if (path == '/gbridge/v1/schedules' && req.method == 'POST') {
          lastCreatedSchedule = await readJson();
          replyJson({'v': 1, 'schedule': {'id': 'sched-1'}}, status: 201);
          return;
        }
        if (path == '/gbridge/v1/speech/transcribe' && req.method == 'POST') {
          lastTranscribedPayload = await readJson();
          replyJson({'v': 1, 'result': {'text': '语音测试成功'}});
          return;
        }
        replyJson({'v': 1});
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      // 1. Connect to remote Mac where /bootstrap returned empty groups: []
      final outcome = await ctrl.connectRemoteInput(
        'http://127.0.0.1:${server.port}/?token=test-pc-token',
      );
      expect(outcome.connected, isTrue);
      // Wait for Wave 1 & deferred Stage 2 hydration (`providerCredentials`) to settle
      for (var i = 0; i < 20; i++) {
        if (container.read(appProvider).providerCredentials.isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }

      final st = container.read(appProvider);
      expect(modelsEndpointHits, greaterThanOrEqualTo(1),
          reason: 'Must not trust empty catalog.groups from /bootstrap');
      expect(st.hasAvailableModels, isTrue);
      expect(st.activeModelProvider, 'zcode-start-plan');
      expect(st.activeModelId, 'claude-sonnet-4-5');
      expect(st.activeHost.isDesktopLanBridge, isTrue);

      // 2. Plugin-managed (`zcode-start-plan`) and `customProviders` (`my-custom-relay`) are surfaced!
      final zcodeCred = st.providerCredentials.where((p) => p.id == 'zcode-start-plan').firstOrNull;
      expect(zcodeCred, isNotNull);
      expect(zcodeCred!.isPluginManaged, isTrue);
      expect(zcodeCred.settingsNs, 'zcode-startplan');

      final customCred = st.providerCredentials.where((p) => p.id == 'my-custom-relay').firstOrNull;
      expect(customCred, isNotNull);
      expect(customCred!.configured, isTrue);

      // 3. Editing a single built-in `openai` model writes `modelOverrides['gpt-4o']` (NOT 1-item `models`!)
      final saveErr = await ctrl.saveModelParams(
        providerId: 'openai',
        modelId: 'gpt-4o',
        previousModelId: 'gpt-4o',
        displayName: 'GPT-4o Tuned',
        contextWindow: 128000,
        maxTokens: 16384,
        reasoning: false,
        supportsImage: true,
      );
      expect(saveErr, isNull);
      expect(lastPatchedSettings, isNotNull);
      final patchedProviders = (storedPiAiValue['providers'] as Map)['openai'] as Map;
      expect(patchedProviders.containsKey('models'), isFalse,
          reason: 'Built-in provider must NOT write a 1-item models array that wipes sibling models');
      expect((patchedProviders['modelOverrides'] as Map)['gpt-4o'], isA<Map>());

      // 4. Remote DeepSeek OAuth callback relay works over authenticated channel
      final signedInOk = await ctrl.completeRemoteDeepSeekCallback(
        'http://127.0.0.1:54321/oauth/callback?code=abc',
      );
      expect(signedInOk, isTrue);
      expect(container.read(appProvider).isAccountSignedIn, isTrue);

      // 5. Schedule creation uses remote host's `America/Los_Angeles` timezone & strips stale Android `/root/workspace` cwd!
      final schedErr = await ctrl.createSchedule(
        name: 'Morning Digest',
        cronExpr: '0 9 * * *',
        humanSchedule: '每天 09:00',
        prompt: 'Summarize news',
      );
      expect(schedErr, isNull);
      expect(lastCreatedSchedule!['timeZone'], 'America/Los_Angeles');
      expect(lastCreatedSchedule!.containsKey('cwd'), isFalse);

      // 6. Speech transcription sends `audioBase64` ONCE without 3x duplicate payload keys!
      final transcript = await ctrl.transcribeRecordedWav(Uint8List.fromList([1, 2, 3, 4]));
      expect(transcript, '语音测试成功');
      expect(lastTranscribedPayload!.containsKey('audioBase64'), isTrue);
      expect(lastTranscribedPayload!.containsKey('audio'), isFalse);
      expect(lastTranscribedPayload!.containsKey('data'), isFalse);
    });

    test(
        'LivePortLoopbackProxy authenticates via cookie, serves clean / paths, allows 2nd-hop ES module imports, and forwards Vite ?import',
        () async {
      final seenPreviewCalls = <String>[];
      final upstreamBridge = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => upstreamBridge.close(force: true));

      upstreamBridge.listen((req) async {
        seenPreviewCalls.add(req.uri.toString());
        if (req.uri.path.endsWith('/index.html') || req.uri.path.endsWith('/preview/5173')) {
          req.response.statusCode = 200;
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/html; charset=utf-8');
          req.response.write('<html><head></head><body><h1>Vite App</h1></body></html>');
        } else {
          req.response.statusCode = 200;
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'application/javascript');
          req.response.write('export const ok = true;');
        }
        await req.response.close();
      });

      final client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${upstreamBridge.port}'),
          token: 'preview-tok',
        ),
      );
      addTearDown(client.dispose);

      final proxy = await startLivePortLoopbackProxy(
        client: client,
        targetPort: 5173,
        inspectorScript: 'window.__GB_INSPECT__ = true;',
      );
      expect(proxy, isNotNull);
      addTearDown(proxy!.dispose);

      final http = HttpClient();
      addTearDown(() => http.close(force: true));

      // 1. Bootstrap URL issues `302 Location: /` + `__gb_lp` HttpOnly cookie!
      final bootReq = await http.getUrl(Uri.parse(proxy.rootUrl));
      bootReq.followRedirects = false;
      final bootRes = await bootReq.close();
      expect(bootRes.statusCode, HttpStatus.found);
      expect(bootRes.headers.value(HttpHeaders.locationHeader), '/');
      final cookie = bootRes.cookies.firstWhere((c) => c.name == '__gb_lp');
      await bootRes.drain<void>();

      // 2. Unauthenticated request without cookie -> 403 Forbidden
      final unauthReq = await http.getUrl(
        Uri.parse(proxy.rootUrl).replace(path: '/src/b.js'),
      );
      final unauthRes = await unauthReq.close();
      expect(unauthRes.statusCode, HttpStatus.forbidden);
      await unauthRes.drain<void>();

      // 3. 2nd-hop ES module import (`Referer: http://127.0.0.1:<port>/src/a.js`, no secret in path/referer!) + `?import` succeeds via cookie!
      final hop2Uri = Uri.parse(proxy.rootUrl).replace(path: '/src/logo.svg', query: 'import');
      final hop2Req = await http.getUrl(hop2Uri);
      hop2Req.cookies.add(cookie);
      hop2Req.headers.set(
        HttpHeaders.refererHeader,
        Uri.parse(proxy.rootUrl).replace(path: '/src/a.js').toString(),
      );
      final hop2Res = await hop2Req.close();
      expect(hop2Res.statusCode, HttpStatus.ok);
      await hop2Res.drain<void>();
      expect(seenPreviewCalls.last, '/gbridge/v1/preview/5173/src/logo.svg?import');
    });
  });
}
