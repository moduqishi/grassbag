import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/settings/dsh_dynamic_sections.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

void _clearPreloadedStatics() {
  GrassBagController.preloadedInitialPrefs = null;
  GrassBagController.preloadedInitialHosts = null;
  GrassBagController.preloadedInitialHostContexts = null;
  GrassBagController.preloadedInitialStartupSnapshot = null;
}

class _LiveHydrateMockServer {
  _LiveHydrateMockServer._(this.server);

  final HttpServer server;
  final List<WebSocket> sockets = <WebSocket>[];
  String sessionId = 'sess-live-1';

  String get baseUrl => 'http://127.0.0.1:${server.port}';

  Future<void> close() async {
    for (final ws in List<WebSocket>.of(sockets)) {
      unawaited(ws.close());
    }
    sockets.clear();
    await server.close(force: true);
  }

  static Future<_LiveHydrateMockServer> start({String sessionId = 'sess-live-1'}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final mock = _LiveHydrateMockServer._(server)..sessionId = sessionId;
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    server.listen((req) async {
      final path = req.uri.path;
      if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        mock.sockets.add(ws);
        ws.add(jsonEncode({
          'op': 'welcome',
          'type': 'welcome',
          'v': 1,
          'bootId': 'boot-home-test',
          'currentSeq': 1,
          'resumed': false,
          'heartbeatMs': 30000,
          'pendingInteractions': const [],
        }));
        ws.listen((_) {}, onDone: () => mock.sockets.remove(ws), onError: (_) => mock.sockets.remove(ws));
        return;
      }

      await utf8.decoder.bind(req).join();
      Future<void> reply(int status, Map<String, dynamic> body) async {
        req.response
          ..statusCode = status
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(body));
        await req.response.close();
      }

      final sessionsPayload = [
        {
          'sessionId': mock.sessionId,
          'title': '上次的远程会话',
          'workspaceId': 'ws-live-1',
          'workspaceName': 'demo-workspace',
          'cwd': '/repo/demo',
          'updatedAt': nowMs,
          'running': false,
        },
      ];
      final workspacesPayload = [
        {
          'workspaceId': 'ws-live-1',
          'title': 'demo-workspace',
          'rootPath': '/repo/demo',
          'explicit': true,
          'sessionIds': [mock.sessionId],
          'sessionCount': 1,
        },
      ];

      if (path == '/gbridge/v1/capabilities' || path == '/gbridge/v1/bootstrap') {
        final caps = {
          'v': 1,
          'bridgeVersion': '0.2.12',
          'bridgeMode': 'lan',
          'dshVersion': '0.3.0',
          'bootId': 'boot-home-test',
          'host': {'platform': 'darwin', 'arch': 'arm64', 'isLocalAndroid': false},
          'domains': {
            'sessions': {'ok': true},
            'workspaces': {'ok': true},
            'models': {'ok': true},
            'account': {'ok': true},
          },
        };
        if (path == '/gbridge/v1/bootstrap') {
          await reply(200, {
            'v': 1,
            'capabilities': caps,
            'sessionsOk': true,
            'workspacesOk': true,
            'modelsOk': true,
            'sessions': sessionsPayload,
            'workspaces': workspacesPayload,
            'models': {
              'groups': [
                {
                  'id': 'official',
                  'name': 'Official',
                  'routable': true,
                  'models': [
                    {'id': 'default-model', 'name': 'Default Model'},
                  ],
                },
              ],
              'routableProviders': ['official'],
              'active': {'provider': 'official', 'model': 'default-model'},
            },
            'account': {
              'fast': true,
              'state': {'status': 'signed-in', 'phase': 'signed-in'},
            },
          });
        } else {
          await reply(200, caps);
        }
        return;
      }

      if (path == '/gbridge/v1/sessions') {
        await reply(200, {'v': 1, 'sessions': sessionsPayload});
        return;
      }
      if (path == '/gbridge/v1/sessions/${mock.sessionId}' ||
          path == '/gbridge/v1/sessions/${mock.sessionId}/turns') {
        await reply(200, {
          'v': 1,
          'sessionId': mock.sessionId,
          'turns': [
            {
              'turnId': 'turn-live-1',
              'userText': '你好',
              'assistantText': '已恢复上次会话内容',
              'status': 'completed',
            },
          ],
          'hasMore': false,
        });
        return;
      }
      if (path == '/gbridge/v1/workspaces') {
        await reply(200, {'v': 1, 'workspaces': workspacesPayload});
        return;
      }
      if (path == '/gbridge/v1/models') {
        await reply(200, {
          'v': 1,
          'groups': [
            {
              'id': 'official',
              'name': 'Official',
              'routable': true,
              'models': [
                {'id': 'default-model', 'name': 'Default Model'},
              ],
            },
          ],
          'routableProviders': ['official'],
          'active': {'provider': 'official', 'model': 'default-model'},
        });
        return;
      }
      if (path == '/gbridge/v1/account') {
        await reply(200, {
          'v': 1,
          'state': {'status': 'signed-in', 'phase': 'signed-in'},
        });
        return;
      }
      await reply(200, {'v': 1, 'ok': true});
    });

    return mock;
  }
}

Map<String, Object> _buildStartupFixture({
  required String activeHostId,
  required HomeDefaultHostMode defaultHostMode,
  String? defaultHostId,
  required HomeStartupDisplay startupDisplay,
  String? remoteAddress,
  String localSessionId = 'local-cached-s1',
  String remoteSessionId = 'remote-cached-s1',
}) {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final remoteAddr = remoteAddress ?? 'https://studio.example.lan:3080';
  final remoteOrigin = Uri.parse(remoteAddr).origin.toLowerCase();
  return <String, Object>{
    'grassbag_app_prefs_v2': jsonEncode(<String, dynamic>{
      'onboardingCompleted': true,
      'activeHostId': activeHostId,
      'homeDefaultHostMode': defaultHostMode.name,
      if (defaultHostId != null) 'homeDefaultHostId': defaultHostId,
      'homeStartupDisplay': startupDisplay.name,
      'glassTier': 'solid',
    }),
    'grassbag_saved_hosts_v2': jsonEncode(<Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'local',
        'isLocal': true,
        'name': '本机',
        'address': '本机内置运行环境',
        'latency': '本地',
        'online': false,
        'bridged': false,
      },
      <String, dynamic>{
        'id': 'remote-studio',
        'isLocal': false,
        'name': 'Mac Studio',
        'address': remoteAddr,
        'latency': '8ms',
        'online': false,
        'bridged': true,
      },
    ]),
    'grassbag_host_contexts_v1': jsonEncode(<String, dynamic>{
      'local': <String, dynamic>{
        'lastHostOrigin': 'local',
        'lastSessionId': localSessionId,
        'lastWorkspace': 'ws-local',
      },
      'remote-studio': <String, dynamic>{
        'lastHostOrigin': remoteOrigin,
        'lastSessionId': remoteSessionId,
        'lastWorkspace': 'ws-remote',
      },
    }),
    'grassbag_startup_snapshot_v1': jsonEncode(<String, dynamic>{
      'local': <String, dynamic>{
        'origin': 'local',
        'updatedAtMs': nowMs,
        'sessions': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': localSessionId,
            'title': '本机上次会话',
            'updatedAt': nowMs,
            'workspaceId': 'ws-local',
            'workspaceName': 'local-ws',
            'cwd': '/workspace/local',
          },
        ],
        'workspaces': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'ws-local',
            'name': 'local-ws',
            'path': '/workspace/local',
            'explicit': true,
            'sessionCount': 1,
          },
        ],
        'activeWorkspace': 'ws-local',
        'modelGroups': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'official',
            'name': 'Official',
            'routable': true,
            'models': <Map<String, dynamic>>[
              <String, dynamic>{'id': 'model-local', 'name': 'Local Model'},
            ],
          },
        ],
        'routableProviders': <String>['official'],
        'activeModelProvider': 'official',
        'activeModelId': 'model-local',
        'modelName': 'Local Model',
        'modelShort': 'Local',
        'accountSignedIn': true,
      },
      'remote-studio': <String, dynamic>{
        'origin': remoteOrigin,
        'updatedAtMs': nowMs,
        'sessions': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': remoteSessionId,
            'title': '远程上次会话',
            'updatedAt': nowMs,
            'workspaceId': 'ws-remote',
            'workspaceName': 'remote-ws',
            'cwd': '/workspace/remote',
          },
        ],
        'workspaces': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'ws-remote',
            'name': 'remote-ws',
            'path': '/workspace/remote',
            'explicit': true,
            'sessionCount': 1,
          },
        ],
        'activeWorkspace': 'ws-remote',
        'modelGroups': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'official',
            'name': 'Official',
            'routable': true,
            'models': <Map<String, dynamic>>[
              <String, dynamic>{'id': 'model-remote', 'name': 'Remote Model'},
            ],
          },
        ],
        'routableProviders': <String>['official'],
        'activeModelProvider': 'official',
        'activeModelId': 'model-remote',
        'modelName': 'Remote Model',
        'modelShort': 'Remote',
        'accountSignedIn': true,
      },
    }),
    'grassbag_offline_history_v1': jsonEncode(<String, dynamic>{
      'local': <String, dynamic>{
        'savedAt': nowMs,
        'sessions': <String, dynamic>{
          localSessionId: <String, dynamic>{
            'id': localSessionId,
            'title': '本机上次会话',
            'group': '今天',
            'updatedAt': nowMs,
            'turns': <Map<String, dynamic>>[
              <String, dynamic>{
                'turnId': 'turn-local-1',
                'userText': '本地问题',
                'assistantText': '本地回复',
                'status': 'completed',
              },
            ],
          },
        },
      },
      'remote-studio': <String, dynamic>{
        'savedAt': nowMs,
        'sessions': <String, dynamic>{
          remoteSessionId: <String, dynamic>{
            'id': remoteSessionId,
            'title': '远程上次会话',
            'group': '今天',
            'updatedAt': nowMs,
            'turns': <Map<String, dynamic>>[
              <String, dynamic>{
                'turnId': 'turn-remote-1',
                'userText': '远程问题',
                'assistantText': '远程回复',
                'status': 'completed',
              },
            ],
          },
        },
      },
    }),
  };
}

Widget _wrapSettingsTestHost({
  required ProviderContainer container,
  required Widget child,
}) {
  final light = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
  final dark = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
  return UncontrolledProviderScope(
    container: container,
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: GrassBagGlassTierScope(
        tier: GrassBagGlassTier.solid,
        child: LiquidGlassWidgets.wrap(
          brightnessResolver: (_) => Brightness.light,
          theme: GrassBagGlassConfig.themeDataFor(
            light,
            dark,
            GrassBagGlassTier.solid,
          ),
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: light.toMaterialTheme(),
            home: GlassAccessibilityScope(child: child),
          ),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    _clearPreloadedStatics();
    GrassBagController.allowLoopbackRemoteForTest = false;
    GrassBagAppleNativeUi.enabled.value = false;
    GrassBagStorage.instance.resetCacheForTest();
  });

  tearDown(() {
    _clearPreloadedStatics();
    GrassBagController.allowLoopbackRemoteForTest = false;
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('GrassBagController.resolveStartupHostId', () {
    const hosts = <ManagedHost>[
      ManagedHost(
        id: 'local',
        isLocal: true,
        name: '本机',
        address: '本机内置运行环境',
        latency: '本地',
        online: false,
        bridged: false,
      ),
      ManagedHost(
        id: 'remote-a',
        isLocal: false,
        name: 'Remote A',
        address: 'https://a.example.lan:3080',
        latency: '5ms',
        online: false,
        bridged: true,
      ),
      ManagedHost(
        id: 'remote-b',
        isLocal: false,
        name: 'Remote B',
        address: 'https://b.example.lan:3080',
        latency: '9ms',
        online: false,
        bridged: false,
      ),
    ];

    test('defaults to local when prefs are null or empty', () {
      expect(GrassBagController.resolveStartupHostId(null, hosts), 'local');
      expect(GrassBagController.resolveStartupHostId(const {}, hosts), 'local');
    });

    test('lastUsed mode honors saved activeHostId and falls back to local if missing', () {
      expect(
        GrassBagController.resolveStartupHostId(
          const {'homeDefaultHostMode': 'lastUsed', 'activeHostId': 'remote-a'},
          hosts,
        ),
        'remote-a',
      );
      expect(
        GrassBagController.resolveStartupHostId(
          const {'activeHostId': 'remote-b'},
          hosts,
        ),
        'remote-b',
      );
      expect(
        GrassBagController.resolveStartupHostId(
          const {'homeDefaultHostMode': 'lastUsed', 'activeHostId': 'deleted-host'},
          hosts,
        ),
        'local',
      );
    });

    test('local mode always resolves to local regardless of activeHostId', () {
      expect(
        GrassBagController.resolveStartupHostId(
          const {
            'homeDefaultHostMode': 'local',
            'homeDefaultHostId': 'remote-a',
            'activeHostId': 'remote-b',
          },
          hosts,
        ),
        'local',
      );
    });

    test('specificHost resolves configured host when present and degrades gracefully when missing', () {
      expect(
        GrassBagController.resolveStartupHostId(
          const {
            'homeDefaultHostMode': 'specificHost',
            'homeDefaultHostId': 'remote-b',
            'activeHostId': 'local',
          },
          hosts,
        ),
        'remote-b',
      );
      // Missing configured host falls back to valid activeHostId first...
      expect(
        GrassBagController.resolveStartupHostId(
          const {
            'homeDefaultHostMode': 'specificHost',
            'homeDefaultHostId': 'removed-host',
            'activeHostId': 'remote-a',
          },
          hosts,
        ),
        'remote-a',
      );
      // ...and to local when activeHostId is also invalid.
      expect(
        GrassBagController.resolveStartupHostId(
          const {
            'homeDefaultHostMode': 'specificHost',
            'homeDefaultHostId': 'removed-host',
            'activeHostId': 'also-gone',
          },
          hosts,
        ),
        'local',
      );
    });
  });

  group('Cold-start host resolution & HomeStartupDisplay zero-flash routing', () {
    test('Frame 0 & atomic hydration boot directly into configured specificHost with warm snapshot', () async {
      SharedPreferences.setMockInitialValues(
        _buildStartupFixture(
          activeHostId: 'local',
          defaultHostMode: HomeDefaultHostMode.specificHost,
          defaultHostId: 'remote-studio',
          startupDisplay: HomeStartupDisplay.newChat,
        ),
      );
      GrassBagStorage.instance.resetCacheForTest();

      final bundle = await GrassBagStorage.instance.preloadStartupBundle();
      GrassBagController.preloadedInitialPrefs = bundle.prefs;
      GrassBagController.preloadedInitialHosts = bundle.savedHosts;
      GrassBagController.preloadedInitialHostContexts = bundle.hostContexts;
      GrassBagController.preloadedInitialStartupSnapshot = bundle.startupSnapshot;

      final container = ProviderContainer();
      addTearDown(container.dispose);

      // Frame 0 already locks onto the configured remote default host (zero switch flash).
      final frame0 = container.read(appProvider);
      expect(frame0.activeHostId, 'remote-studio');
      expect(frame0.homeDefaultHostMode, HomeDefaultHostMode.specificHost);
      expect(frame0.homeDefaultHostId, 'remote-studio');
      expect(frame0.homeStartupDisplay, HomeStartupDisplay.newChat);
      expect(frame0.sessions.map((s) => s.id), ['remote-cached-s1']);
      expect(frame0.activeModelId, 'model-remote');
      expect(frame0.activeSessionId, isNull);
      expect(frame0.turns, isEmpty);

      await Future<void>.delayed(const Duration(milliseconds: 60));

      final settled = container.read(appProvider);
      expect(settled.startupStorageHydrated, isTrue);
      expect(settled.activeHostId, 'remote-studio');
      expect(settled.activeSessionId, isNull);
      expect(settled.turns, isEmpty);
      expect(settled.sessions.map((s) => s.id), ['remote-cached-s1']);
      expect(settled.workspaces.map((w) => w.id), ['ws-remote']);
    });

    test('HomeStartupDisplay.newChat skips _computeCachedLastSessionPreview while lastChat restores it', () async {
      // 1) newChat: keeps welcome stage (activeSessionId == null, turns empty) while keeping warm snapshot
      SharedPreferences.setMockInitialValues(
        _buildStartupFixture(
          activeHostId: 'local',
          defaultHostMode: HomeDefaultHostMode.local,
          startupDisplay: HomeStartupDisplay.newChat,
        ),
      );
      GrassBagStorage.instance.resetCacheForTest();
      final bundleNew = await GrassBagStorage.instance.preloadStartupBundle();
      GrassBagController.preloadedInitialPrefs = bundleNew.prefs;
      GrassBagController.preloadedInitialHosts = bundleNew.savedHosts;
      GrassBagController.preloadedInitialHostContexts = bundleNew.hostContexts;
      GrassBagController.preloadedInitialStartupSnapshot = bundleNew.startupSnapshot;

      final containerNew = ProviderContainer();
      addTearDown(containerNew.dispose);
      // Trigger lazy provider creation so `_hydrateFromStorageAndNative()` starts immediately.
      expect(containerNew.read(appProvider).activeSessionId, isNull);
      for (var i = 0; i < 20 && !containerNew.read(appProvider).startupStorageHydrated; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }

      final stateNew = containerNew.read(appProvider);
      expect(stateNew.startupStorageHydrated, isTrue);
      expect(stateNew.homeStartupDisplay, HomeStartupDisplay.newChat);
      expect(stateNew.activeSessionId, isNull);
      expect(stateNew.turns, isEmpty);
      expect(stateNew.sessions.map((s) => s.id), ['local-cached-s1']);
      expect(stateNew.modelGroups, isNotEmpty);

      // 2) lastChat: restores cached last session preview cleanly
      _clearPreloadedStatics();
      SharedPreferences.setMockInitialValues(
        _buildStartupFixture(
          activeHostId: 'local',
          defaultHostMode: HomeDefaultHostMode.local,
          startupDisplay: HomeStartupDisplay.lastChat,
        ),
      );
      GrassBagStorage.instance.resetCacheForTest();
      final bundleLast = await GrassBagStorage.instance.preloadStartupBundle();
      GrassBagController.preloadedInitialPrefs = bundleLast.prefs;
      GrassBagController.preloadedInitialHosts = bundleLast.savedHosts;
      GrassBagController.preloadedInitialHostContexts = bundleLast.hostContexts;
      GrassBagController.preloadedInitialStartupSnapshot = bundleLast.startupSnapshot;

      final containerLast = ProviderContainer();
      addTearDown(containerLast.dispose);
      expect(containerLast.read(appProvider).activeHostId, 'local');
      for (var i = 0; i < 20 && !containerLast.read(appProvider).startupStorageHydrated; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }

      final stateLast = containerLast.read(appProvider);
      expect(stateLast.startupStorageHydrated, isTrue);
      expect(stateLast.homeStartupDisplay, HomeStartupDisplay.lastChat);
      expect(stateLast.activeSessionId, 'local-cached-s1');
      expect(stateLast.turns, isNotEmpty);
    });

    test('HomeStartupDisplay.newChat prevents _hydrateLiveDomains from restoring savedSid while lastChat restores it',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await _LiveHydrateMockServer.start(sessionId: 'sess-live-42');
        addTearDown(server.close);
        GrassBagController.allowLoopbackRemoteForTest = true;

        // Case A: newChat -> live Stage 0a hydrates sessions/workspaces/models, keeps activeSessionId == null
        SharedPreferences.setMockInitialValues(
          _buildStartupFixture(
            activeHostId: 'local',
            defaultHostMode: HomeDefaultHostMode.specificHost,
            defaultHostId: 'remote-studio',
            startupDisplay: HomeStartupDisplay.newChat,
            remoteAddress: server.baseUrl,
            remoteSessionId: 'sess-live-42',
          ),
        );
        GrassBagStorage.instance.resetCacheForTest();
        final bundleNew = await GrassBagStorage.instance.preloadStartupBundle();
        GrassBagController.preloadedInitialPrefs = bundleNew.prefs;
        GrassBagController.preloadedInitialHosts = bundleNew.savedHosts;
        GrassBagController.preloadedInitialHostContexts = bundleNew.hostContexts;
        GrassBagController.preloadedInitialStartupSnapshot = bundleNew.startupSnapshot;

        final containerNew = ProviderContainer();
        addTearDown(containerNew.dispose);
        final ctrlNew = containerNew.read(appProvider.notifier);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await ctrlNew.switchHost('remote-studio', awaitConnect: true, savePreviousContext: false);
        await Future<void>.delayed(const Duration(milliseconds: 120));

        final liveNew = containerNew.read(appProvider);
        expect(liveNew.activeHostId, 'remote-studio');
        expect(liveNew.connectionPhase, ConnectionPhase.connected);
        expect(liveNew.sessions.map((s) => s.id), contains('sess-live-42'));
        expect(liveNew.activeSessionId, isNull);
        expect(liveNew.turns, isEmpty);

        // Case B: lastChat -> live Stage 0a restores savedSid cleanly
        _clearPreloadedStatics();
        SharedPreferences.setMockInitialValues(
          _buildStartupFixture(
            activeHostId: 'local',
            defaultHostMode: HomeDefaultHostMode.specificHost,
            defaultHostId: 'remote-studio',
            startupDisplay: HomeStartupDisplay.lastChat,
            remoteAddress: server.baseUrl,
            remoteSessionId: 'sess-live-42',
          ),
        );
        GrassBagStorage.instance.resetCacheForTest();
        final bundleLast = await GrassBagStorage.instance.preloadStartupBundle();
        GrassBagController.preloadedInitialPrefs = bundleLast.prefs;
        GrassBagController.preloadedInitialHosts = bundleLast.savedHosts;
        GrassBagController.preloadedInitialHostContexts = bundleLast.hostContexts;
        GrassBagController.preloadedInitialStartupSnapshot = bundleLast.startupSnapshot;

        final containerLast = ProviderContainer();
        addTearDown(containerLast.dispose);
        final ctrlLast = containerLast.read(appProvider.notifier);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await ctrlLast.switchHost('remote-studio', awaitConnect: true, savePreviousContext: false);
        await Future<void>.delayed(const Duration(milliseconds: 120));

        final liveLast = containerLast.read(appProvider);
        expect(liveLast.activeHostId, 'remote-studio');
        expect(liveLast.connectionPhase, ConnectionPhase.connected);
        expect(liveLast.activeSessionId, 'sess-live-42');
      }, LoopbackHttpOverrides());
    });
  });

  group('Host removal & Config Sync fallback', () {
    test('removeRemoteHost resets configured default host back to lastUsed and persists', () async {
      SharedPreferences.setMockInitialValues(
        _buildStartupFixture(
          activeHostId: 'local',
          defaultHostMode: HomeDefaultHostMode.specificHost,
          defaultHostId: 'remote-studio',
          startupDisplay: HomeStartupDisplay.newChat,
        ),
      );
      GrassBagStorage.instance.resetCacheForTest();
      final bundle = await GrassBagStorage.instance.preloadStartupBundle();
      GrassBagController.preloadedInitialPrefs = bundle.prefs;
      GrassBagController.preloadedInitialHosts = bundle.savedHosts;

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(container.read(appProvider).homeDefaultHostMode, HomeDefaultHostMode.specificHost);
      expect(container.read(appProvider).homeDefaultHostId, 'remote-studio');

      ctrl.removeRemoteHost('remote-studio');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final after = container.read(appProvider);
      expect(after.homeDefaultHostMode, HomeDefaultHostMode.lastUsed);
      expect(after.homeDefaultHostId, isNull);
      expect(after.hosts.any((h) => h.id == 'remote-studio'), isFalse);

      final persistedPrefs = await GrassBagStorage.instance.loadPrefs();
      expect(persistedPrefs?['homeDefaultHostMode'], 'lastUsed');
      expect(persistedPrefs?.containsKey('homeDefaultHostId'), isFalse);
      expect(persistedPrefs?['homeStartupDisplay'], 'newChat');
    });

    test('exportConfigJson & cross-device importConfigJson preserve valid prefs and degrade unknown default host',
        () async {
      SharedPreferences.setMockInitialValues(
        _buildStartupFixture(
          activeHostId: 'local',
          defaultHostMode: HomeDefaultHostMode.specificHost,
          defaultHostId: 'remote-studio',
          startupDisplay: HomeStartupDisplay.newChat,
        ),
      );
      GrassBagStorage.instance.resetCacheForTest();
      final bundle = await GrassBagStorage.instance.preloadStartupBundle();
      GrassBagController.preloadedInitialPrefs = bundle.prefs;
      GrassBagController.preloadedInitialHosts = bundle.savedHosts;

      final sourceContainer = ProviderContainer();
      addTearDown(sourceContainer.dispose);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final exportedJson = sourceContainer.read(appProvider.notifier).exportConfigJson();
      final decoded = jsonDecode(exportedJson) as Map<String, dynamic>;
      final exportedPrefs = decoded['prefs'] as Map<String, dynamic>;
      expect(exportedPrefs['homeDefaultHostMode'], 'specificHost');
      expect(exportedPrefs['homeDefaultHostId'], 'remote-studio');
      expect(exportedPrefs['homeStartupDisplay'], 'newChat');

      // Cross-device prefs-only import where 'remote-studio' does NOT exist on target device:
      _clearPreloadedStatics();
      SharedPreferences.setMockInitialValues(<String, Object>{});
      GrassBagStorage.instance.resetCacheForTest();
      final targetContainer = ProviderContainer();
      addTearDown(targetContainer.dispose);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final targetCtrl = targetContainer.read(appProvider.notifier);

      final prefsOnlyPayload = jsonEncode(<String, dynamic>{
        'schema': 'grassbag-app-config-v3',
        'prefs': exportedPrefs,
      });
      expect(targetCtrl.importConfigJson(prefsOnlyPayload), isTrue);

      final importedState = targetContainer.read(appProvider);
      expect(importedState.homeDefaultHostMode, HomeDefaultHostMode.lastUsed);
      expect(importedState.homeDefaultHostId, isNull);
      expect(importedState.homeStartupDisplay, HomeStartupDisplay.newChat);

      // Full import including hosts restores specificHost cleanly:
      expect(targetCtrl.importConfigJson(exportedJson), isTrue);
      final fullImported = targetContainer.read(appProvider);
      expect(fullImported.homeDefaultHostMode, HomeDefaultHostMode.specificHost);
      expect(fullImported.homeDefaultHostId, 'remote-studio');
    });
  });

  group('Settings UI & host detail bidirectional linkage', () {
    testWidgets('offline General settings Startup & Home section switches display mode and default host and persists',
        (tester) async {
      SharedPreferences.setMockInitialValues(
        _buildStartupFixture(
          activeHostId: 'local',
          defaultHostMode: HomeDefaultHostMode.lastUsed,
          startupDisplay: HomeStartupDisplay.lastChat,
        ),
      );
      GrassBagStorage.instance.resetCacheForTest();
      final bundle = await tester.runAsync(() => GrassBagStorage.instance.preloadStartupBundle());
      GrassBagController.preloadedInitialPrefs = bundle!.prefs;
      GrassBagController.preloadedInitialHosts = bundle.savedHosts;

      final container = ProviderContainer();
      addTearDown(container.dispose);

      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrapSettingsTestHost(
          container: container,
          child: const Scaffold(
            body: SingleChildScrollView(
              padding: EdgeInsets.all(16),
              child: DshGeneralSettingsView(),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));

      expect(find.byKey(const ValueKey('settings-home-startup-section')), findsOneWidget);
      expect(find.text('启动与主页'), findsOneWidget);
      expect(find.text('主页默认主机'), findsOneWidget);
      expect(find.text('启动默认显示'), findsOneWidget);

      // Switch startup display to "新会话"
      await tester.tap(find.text('新会话'));
      await tester.pump(const Duration(milliseconds: 120));
      expect(container.read(appProvider).homeStartupDisplay, HomeStartupDisplay.newChat);

      // Open default host picker sheet and select remote host "Mac Studio"
      await tester.tap(find.byKey(const ValueKey('setting-home-default-host-tile')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('选择主页默认主机'), findsOneWidget);
      expect(find.byKey(const ValueKey('home-default-host-opt-lastUsed')), findsOneWidget);
      expect(find.byKey(const ValueKey('home-default-host-opt-local')), findsOneWidget);
      expect(find.byKey(const ValueKey('home-default-host-opt-remote-studio')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('home-default-host-opt-remote-studio')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final state = container.read(appProvider);
      expect(state.homeDefaultHostMode, HomeDefaultHostMode.specificHost);
      expect(state.homeDefaultHostId, 'remote-studio');
      expect(find.text('Mac Studio'), findsWidgets);

      final persisted = await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        return GrassBagStorage.instance.loadPrefs();
      });
      expect(persisted?['homeDefaultHostMode'], 'specificHost');
      expect(persisted?['homeDefaultHostId'], 'remote-studio');
      expect(persisted?['homeStartupDisplay'], 'newChat');
      // Dispose controller before widget teardown so no pending timers leak into FakeAsync checks.
      container.dispose();
    });

    testWidgets('Host detail section toggles default home host bidirectionally and search aliases match',
        (tester) async {
      // Verify search aliases cover startup / default host / new chat keywords
      for (final kw in const ['启动', '默认主机', '主页', '上次聊天', '新会话']) {
        expect(
          settingsSectionMatchesQuery(
            SettingsSection.general,
            title: SettingsSection.general.title,
            summary: '',
            groupTitle: '',
            rawQuery: kw,
          ),
          isTrue,
          reason: 'SettingsSection.general should match "$kw"',
        );
      }
      expect(
        settingsSectionMatchesQuery(
          SettingsSection.hosts,
          title: SettingsSection.hosts.title,
          summary: '',
          groupTitle: '',
          rawQuery: '默认主机',
        ),
        isTrue,
      );

      SharedPreferences.setMockInitialValues(
        _buildStartupFixture(
          activeHostId: 'local',
          defaultHostMode: HomeDefaultHostMode.lastUsed,
          startupDisplay: HomeStartupDisplay.lastChat,
        ),
      );
      GrassBagStorage.instance.resetCacheForTest();
      final bundle = await tester.runAsync(() => GrassBagStorage.instance.preloadStartupBundle());
      GrassBagController.preloadedInitialPrefs = bundle!.prefs;
      GrassBagController.preloadedInitialHosts = bundle.savedHosts;

      final container = ProviderContainer();
      addTearDown(container.dispose);

      tester.view.physicalSize = const Size(420, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrapSettingsTestHost(
          container: container,
          child: SettingsPage(
            initialSection: SettingsSection.hosts,
            initialHostDetailId: 'remote-studio',
            onOpenWebUi: () {},
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));

      final tileFinder = find.byKey(const ValueKey('host-detail-home-default-tile-remote-studio'));
      await tester.ensureVisible(tileFinder);
      await tester.pump(const Duration(milliseconds: 80));
      expect(tileFinder, findsOneWidget);
      expect(find.text('设为主页默认主机'), findsOneWidget);

      // Enable as default home host
      await tester.tap(tileFinder);
      await tester.pump(const Duration(milliseconds: 120));
      expect(container.read(appProvider).homeDefaultHostMode, HomeDefaultHostMode.specificHost);
      expect(container.read(appProvider).homeDefaultHostId, 'remote-studio');
      expect(find.text('已设为主页默认主机'), findsOneWidget);

      // Tap again to cancel back to lastUsed
      await tester.tap(tileFinder);
      await tester.pump(const Duration(milliseconds: 120));
      expect(container.read(appProvider).homeDefaultHostMode, HomeDefaultHostMode.lastUsed);
      expect(container.read(appProvider).homeDefaultHostId, isNull);
      expect(find.text('设为主页默认主机'), findsOneWidget);

      final persisted = await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        return GrassBagStorage.instance.loadPrefs();
      });
      expect(persisted?['homeDefaultHostMode'], 'lastUsed');
      expect(persisted?.containsKey('homeDefaultHostId'), isFalse);
      container.dispose();
    });
  });
}
