import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

class _TempConfigMockHost {
  _TempConfigMockHost({
    this.defaultPermission = 'workspace-write',
    this.defaultPreset = 'standard',
  });

  final String defaultPermission;
  final String defaultPreset;
  bool advertiseSessionModel = true;

  late HttpServer server;
  int get port => server.port;

  final List<Map<String, dynamic>> createPayloads = [];
  final List<Map<String, dynamic>> temporaryModelCalls = [];
  final List<Map<String, dynamic>> permissionCalls = [];
  final List<Map<String, dynamic>> planCommandCalls = [];
  final List<Map<String, dynamic>> teamCalls = [];
  final List<Map<String, dynamic>> settingsWrites = [];
  final List<String> sentSessionIds = [];
  int _ephemCounter = 0;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path;
      if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((raw) {
          try {
            final msg = jsonDecode(raw.toString());
            if (msg is Map && msg['op'] == 'hello') {
              ws.add(jsonEncode({
                'op': 'welcome',
                'v': 1,
                'bootId': 'boot-temp-cfg',
                'serverSeq': 1,
                'replayed': 0,
                'gap': false,
              }));
            } else if (msg is Map && msg['op'] == 'ping') {
              ws.add(jsonEncode({'op': 'pong', 'id': msg['id']}));
            }
          } catch (_) {}
        });
        return;
      }

      final bodyText = await utf8.decoder.bind(req).join();
      final body = bodyText.trim().isNotEmpty ? jsonDecode(bodyText) : const <String, dynamic>{};
      final bodyMap = body is Map ? Map<String, dynamic>.from(body) : <String, dynamic>{};

      Future<void> replyJson(Map<String, dynamic> data, {int status = 200}) async {
        req.response.statusCode = status;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(data));
        await req.response.close();
      }

      final capabilitiesPayload = {
        'v': 1,
        'ok': true,
        'bridgeVersion': '0.2.1',
        'dshVersion': '1.0.0-test',
        'bootId': 'boot-temp-cfg',
        'host': {'name': 'MacStudio', 'platform': 'darwin', 'arch': 'arm64'},
        'transport': {'wsPath': '/gbridge/v1/stream', 'coalesceMs': 16, 'replayCapacity': 200},
        'domains': {
          'chat': {
            'ok': true,
            'features': [
              'ephemeral',
              if (advertiseSessionModel) 'ephemeralSessionModel',
            ],
          },
          'models': {'ok': true, 'features': ['catalog']},
          'settings': {'ok': true, 'features': ['schema', 'patch', 'freshDefaultModelSettings']},
          'presets': {'ok': true, 'features': ['list', 'select']},
          'permissions': {'ok': true, 'features': ['catalog']},
          'files': {'ok': true, 'features': ['workspaces', 'browse', 'upload']},
        },
        'endpointsCount': 42,
      };

      if (path == '/gbridge/v1/health' || path == '/gbridge/v1/capabilities') {
        await replyJson(capabilitiesPayload);
        return;
      }

      if (path == '/gbridge/v1/bootstrap') {
        await replyJson({
          'v': 1,
          'capabilities': capabilitiesPayload,
          'sessions': [
            {
              'sessionId': 'sess-ordinary-1',
              'title': '普通历史会话',
              'updatedAt': DateTime.now().millisecondsSinceEpoch,
              'running': false,
            },
          ],
          'sessionsOk': true,
          'workspaces': [
            {'id': 'ws-1', 'workspaceId': 'ws-1', 'name': 'grassbag', 'title': 'grassbag', 'path': '/Users/test/grassbag'},
          ],
        });
        return;
      }

      if (path == '/gbridge/v1/sessions' && req.method == 'GET') {
        await replyJson({
          'v': 1,
          'sessions': [
            {
              'id': 'sess-ordinary-1',
              'title': '普通历史会话',
              'updatedAt': DateTime.now().millisecondsSinceEpoch,
            },
          ],
        });
        return;
      }

      if (path == '/gbridge/v1/sessions' && req.method == 'POST') {
        createPayloads.add(bodyMap);
        final isEphem = bodyMap['ephemeral'] == true;
        final sid = isEphem ? 'ephem-live-${++_ephemCounter}' : 'sess-new-$_ephemCounter';
        final tempModel = bodyMap['temporaryModel'];
        if (tempModel is Map) {
          temporaryModelCalls.add(Map<String, dynamic>.from(tempModel));
        }
        await replyJson(
          {
            'v': 1,
            'session': {
              'sessionId': sid,
              'ephemeral': isEphem,
              if (isEphem) 'ephemeralLease': 'lease_temp_cfg_1234567890_abcdef',
              if (isEphem) 'cwd': '/tmp/.grassbag-ephemeral/$sid',
            },
          },
          status: 201,
        );
        return;
      }

      if (path.startsWith('/gbridge/v1/sessions/') &&
          path.endsWith('/temporary-model') &&
          req.method == 'PUT') {
        final sid = path.split('/')[4];
        temporaryModelCalls.add(bodyMap);
        await replyJson({
          'v': 1,
          'sessionId': sid,
          'ephemeral': true,
          'result': {
            'selected': {
              'provider': bodyMap['provider'],
              'model': bodyMap['model'],
              if (bodyMap['reasoningEffort'] != null) 'reasoningEffort': bodyMap['reasoningEffort'],
            },
          },
        });
        return;
      }

      if (path.startsWith('/gbridge/v1/sessions/') &&
          path.endsWith('/permission') &&
          req.method == 'PUT') {
        final sid = path.split('/')[4];
        permissionCalls.add({'sessionId': sid, ...bodyMap});
        await replyJson({
          'v': 1,
          'ok': true,
          'sessionId': sid,
          'preset': bodyMap['preset'],
        });
        return;
      }

      if (path.startsWith('/gbridge/v1/sessions/') &&
          (path.endsWith('/commands') || path.endsWith('/commands/execute')) &&
          req.method == 'POST') {
        final sid = path.split('/')[4];
        planCommandCalls.add({'sessionId': sid, ...bodyMap});
        await replyJson({
          'v': 1,
          'ok': true,
          'kind': 'success',
          'result': {'kind': 'success', 'ok': true},
        });
        return;
      }

      if (path.startsWith('/gbridge/v1/sessions/') &&
          path.endsWith('/team') &&
          req.method == 'POST') {
        final sid = path.split('/')[4];
        teamCalls.add({'sessionId': sid, ...bodyMap});
        await replyJson({
          'v': 1,
          'ok': true,
          'result': {'enabled': bodyMap['enabled'] == true},
        });
        return;
      }

      if (path.startsWith('/gbridge/v1/sessions/') &&
          path.endsWith('/messages') &&
          req.method == 'POST') {
        final sid = path.split('/')[4];
        sentSessionIds.add(sid);
        await replyJson({
          'v': 1,
          'ok': true,
          'accepted': true,
          'turnId': 'turn-${sentSessionIds.length}',
        });
        return;
      }

      if (path.startsWith('/gbridge/v1/sessions/') && req.method == 'DELETE') {
        await replyJson({'v': 1, 'ok': true, 'deleted': true});
        return;
      }

      if (path.startsWith('/gbridge/v1/sessions/') && req.method == 'GET') {
        final sid = path.split('/')[4];
        await replyJson({
          'v': 1,
          'session': {'id': sid, 'title': '普通历史会话'},
          'turns': [
            {
              'turnId': 't-ord-1',
              'status': 'completed',
              'userMessage': {'id': 'u-1', 'text': '历史消息'},
              'steps': [],
            },
          ],
          'hasMore': false,
        });
        return;
      }

      if (path == '/gbridge/v1/models') {
        await replyJson({
          'v': 1,
          'catalog': {
            'default': {'provider': 'deepseek', 'model': 'deepseek-chat'},
            'routableProviders': ['deepseek', 'anthropic'],
            'groups': [
              {
                'id': 'deepseek',
                'name': 'DeepSeek',
                'routable': true,
                'models': [
                  {
                    'id': 'deepseek-chat',
                    'name': 'DeepSeek Chat',
                    'provider': 'deepseek',
                    'reasoning': {
                      'defaultEffort': 'low',
                      'efforts': [
                        {'id': 'low'},
                        {'id': 'high'},
                      ],
                    },
                  },
                ],
              },
              {
                'id': 'anthropic',
                'name': 'Anthropic',
                'routable': true,
                'models': [
                  {
                    'id': 'claude-sonnet-4',
                    'name': 'Claude Sonnet 4',
                    'provider': 'anthropic',
                    'reasoning': {
                      'defaultEffort': 'medium',
                      'efforts': [
                        {'id': 'low'},
                        {'id': 'medium'},
                        {'id': 'high'},
                      ],
                    },
                  },
                ],
              },
            ],
          },
        });
        return;
      }

      if (path == '/gbridge/v1/presets') {
        await replyJson({
          'v': 1,
          'selectedDefault': defaultPreset,
          'presets': [
            {'id': 'standard', 'title': '标准助手', 'enabled': true, 'isDefault': defaultPreset == 'standard'},
            {'id': 'minimal', 'title': '极简轻量', 'enabled': true, 'isDefault': defaultPreset == 'minimal'},
            {'id': 'ptc', 'title': '深度工程', 'enabled': true, 'isDefault': defaultPreset == 'ptc'},
          ],
        });
        return;
      }

      if (path == '/gbridge/v1/permissions/catalog') {
        await replyJson({
          'v': 1,
          'catalog': {
            'defaultPreset': defaultPermission,
            'options': [
              {'value': 'read-only', 'name': '只读模式'},
              {'value': 'workspace-write', 'name': '工作区写入'},
              {'value': 'danger-full-access', 'name': '完全访问'},
            ],
          },
        });
        return;
      }

      if (path == '/gbridge/v1/settings/schema') {
        await replyJson({
          'v': 1,
          'description': {
            'namespaces': [
              {
                'ns': 'permissions',
                'value': {'defaultPreset': defaultPermission},
                'writable': true,
              },
              {
                'ns': 'preset-registry',
                'value': {'selectedDefault': defaultPreset},
                'writable': true,
              },
              {
                'ns': 'default-model',
                'value': {'provider': 'deepseek', 'model': 'deepseek-chat'},
                'writable': true,
              },
            ],
          },
        });
        return;
      }

      if (path == '/gbridge/v1/settings/patch' || path == '/gbridge/v1/settings/mutate') {
        settingsWrites.add(bodyMap);
        await replyJson({'v': 1, 'ok': true});
        return;
      }

      await replyJson({'v': 1, 'ok': true});
    });
  }

  Future<void> stop() => server.close(force: true);
}

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    HttpOverrides.global = LoopbackHttpOverrides();
  });

  setUp(() {
    GrassBagController.allowLoopbackRemoteForTest = true;
    GrassBagController.preloadedInitialPrefs = null;
    GrassBagController.preloadedInitialHosts = null;
    GrassBagController.preloadedInitialHostContexts = null;
    GrassBagController.preloadedInitialStartupSnapshot = null;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });

  tearDown(() {
    GrassBagController.preloadedInitialPrefs = null;
    GrassBagController.preloadedInitialHosts = null;
    GrassBagController.preloadedInitialHostContexts = null;
    GrassBagController.preloadedInitialStartupSnapshot = null;
  });

  test('Temporary Chat persists and restores model/effort, preset, permission, planMode and teamMode across exit, session switch, new temp chat, and first send', () async {
      final host = _TempConfigMockHost();
      await host.start();
      addTearDown(host.stop);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      final added = ctrl.addRemoteHost(
        'http://127.0.0.1:${host.port}/?token=test-tok',
        name: 'MacStudio',
        autoProbe: false,
        silent: true,
      )!;
      await ctrl.switchHost(added.id, awaitConnect: true);
      await _waitUntil(() =>
          ctrl.state.isDshConnected &&
          ctrl.state.modelGroups.length == 2 &&
          ctrl.state.presets.length == 3 &&
          ctrl.state.activeModelId == 'deepseek-chat');

      // Enter Temporary Chat and adjust ALL configurable controls.
      ctrl.startTemporaryChat(announce: false);
      expect(ctrl.state.isTemporaryChat, isTrue);

      final modelOk = await ctrl.setModel(
        'Claude Sonnet 4',
        'Sonnet 4',
        provider: 'anthropic',
        modelId: 'claude-sonnet-4',
        effortId: 'high',
        effort: '高',
        silent: true,
      );
      expect(modelOk, isTrue);
      await ctrl.setPreset('minimal');
      await ctrl.setPermission('read-only');
      expect(await ctrl.setPlanMode(true), isTrue);
      expect(await ctrl.setTeamMode(true), isTrue);

      // Verify immediate effect in state and zero writes to ordinary host settings.
      expect(ctrl.state.selectedModelProvider, 'anthropic');
      expect(ctrl.state.selectedModelId, 'claude-sonnet-4');
      expect(ctrl.state.selectedModelEffortId, 'high');
      expect(ctrl.state.activePresetId, 'minimal');
      expect(ctrl.state.activePermissionId, 'read-only');
      expect(ctrl.state.planMode, isTrue);
      expect(ctrl.state.teamMode, isTrue);
      expect(host.settingsWrites, isEmpty);

      // Exit Temporary Chat -> ordinary defaults must remain completely isolated.
      ctrl.exitTemporaryChat(silent: true);
      expect(ctrl.state.isTemporaryChat, isFalse);
      expect(ctrl.state.selectedModelId, 'deepseek-chat');
      expect(ctrl.state.activePresetId, 'standard');
      expect(ctrl.state.activePermissionId, 'workspace-write');
      expect(ctrl.state.planMode, isFalse);
      expect(ctrl.state.teamMode, isFalse);

      // Switch to an ordinary session and then re-enter Temporary Chat -> all configs restore!
      ctrl.selectSession('sess-ordinary-1');
      await _waitUntil(() => ctrl.state.activeSessionId == 'sess-ordinary-1' && !ctrl.state.loadingSession);

      ctrl.startTemporaryChat(announce: false);
      expect(ctrl.state.isTemporaryChat, isTrue);
      expect(ctrl.state.selectedModelProvider, 'anthropic');
      expect(ctrl.state.selectedModelId, 'claude-sonnet-4');
      expect(ctrl.state.selectedModelEffortId, 'high');
      expect(ctrl.state.activePresetId, 'minimal');
      expect(ctrl.state.activePermissionId, 'read-only');
      expect(ctrl.state.planMode, isTrue);
      expect(ctrl.state.teamMode, isTrue);

      // Send Turn 1 -> verify ALL restored configs are sent and applied to the ephemeral session.
      expect(await ctrl.sendPrompt('第一条临时消息'), isTrue);
      expect(host.createPayloads, hasLength(1));
      final create = host.createPayloads.single;
      expect(create['ephemeral'], isTrue);
      expect(create['presetId'], 'minimal');
      expect(create['permission'], 'read-only');
      expect(host.temporaryModelCalls, hasLength(1));
      expect(host.temporaryModelCalls.single['provider'], 'anthropic');
      expect(host.temporaryModelCalls.single['model'], 'claude-sonnet-4');
      expect(host.temporaryModelCalls.single['reasoningEffort'], 'high');
      expect(host.planCommandCalls, hasLength(1));
      expect(host.planCommandCalls.single['command'], '/plan');
      expect(host.teamCalls, hasLength(1));
      expect(host.teamCalls.single['enabled'], isTrue);
      expect(host.settingsWrites, isEmpty);

      // Start a brand-new Temporary Chat while already in a started Temporary Chat -> all configs still restored!
      ctrl.startTemporaryChat(announce: false);
      expect(ctrl.state.isTemporaryChat, isTrue);
      expect(ctrl.state.activeSessionId, isNull);
      expect(ctrl.state.selectedModelProvider, 'anthropic');
      expect(ctrl.state.selectedModelId, 'claude-sonnet-4');
      expect(ctrl.state.selectedModelEffortId, 'high');
      expect(ctrl.state.activePresetId, 'minimal');
      expect(ctrl.state.activePermissionId, 'read-only');
      expect(ctrl.state.planMode, isTrue);
      expect(ctrl.state.teamMode, isTrue);
  });

  test('Temporary Chat configs survive cold restart (preloadStartupBundle + async prefs) with zero sensitive trace in SharedPreferences', () async {
      final host = _TempConfigMockHost();
      await host.start();
      addTearDown(host.stop);

      late String hostId;
      // Session 1: configure Temporary Chat and persist to SharedPreferences.
      final container1 = ProviderContainer();
      final ctrl1 = container1.read(appProvider.notifier);
      final added = ctrl1.addRemoteHost(
        'http://127.0.0.1:${host.port}/?token=test-tok',
        name: 'ColdRestartHost',
        autoProbe: false,
        silent: true,
      )!;
      hostId = added.id;
      await ctrl1.switchHost(hostId, awaitConnect: true);
      await _waitUntil(() =>
          ctrl1.state.isDshConnected &&
          ctrl1.state.modelGroups.length == 2 &&
          ctrl1.state.presets.length == 3);

      ctrl1.startTemporaryChat(announce: false);
      expect(
        await ctrl1.setModel(
          'Claude Sonnet 4',
          'Sonnet 4',
          provider: 'anthropic',
          modelId: 'claude-sonnet-4',
          effortId: 'high',
          effort: '高',
          silent: true,
        ),
        isTrue,
      );
      await ctrl1.setPreset('ptc');
      await ctrl1.setPermission('auto');
      expect(await ctrl1.setPlanMode(true), isTrue);
      expect(await ctrl1.setTeamMode(true), isTrue);
      expect(await ctrl1.sendPrompt('绝密临时正文内容不应落盘'), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      container1.dispose();

      // Verify zero sensitive trace (message text / ephemeral sessionId / sandbox path) in SharedPreferences.
      final rawPrefs = await SharedPreferences.getInstance();
      for (final key in rawPrefs.getKeys()) {
        final val = rawPrefs.get(key)?.toString() ?? '';
        expect(val.contains('绝密临时正文内容不应落盘'), isFalse, reason: 'Key $key leaked temp chat text');
        expect(val.contains('ephem-live-'), isFalse, reason: 'Key $key leaked ephemeral sessionId');
        expect(val.contains('.grassbag-ephemeral'), isFalse, reason: 'Key $key leaked temp sandbox path');
      }

      // Cold restart 1: with preloadStartupBundle (Frame-0 fast path).
      final bundle = await GrassBagStorage.instance.preloadStartupBundle();
      GrassBagController.preloadedInitialPrefs = bundle.prefs;
      GrassBagController.preloadedInitialHosts = bundle.savedHosts;
      GrassBagController.preloadedInitialHostContexts = bundle.hostContexts;
      GrassBagController.preloadedInitialStartupSnapshot = bundle.startupSnapshot;

      final container2 = ProviderContainer();
      addTearDown(container2.dispose);
      final ctrl2 = container2.read(appProvider.notifier);
      await ctrl2.switchHost(hostId, awaitConnect: true);
      await _waitUntil(() =>
          ctrl2.state.isDshConnected &&
          ctrl2.state.modelGroups.length == 2 &&
          ctrl2.state.presets.length == 3);

      ctrl2.startTemporaryChat(announce: false);
      expect(ctrl2.state.selectedModelProvider, 'anthropic');
      expect(ctrl2.state.selectedModelId, 'claude-sonnet-4');
      expect(ctrl2.state.selectedModelEffortId, 'high');
      expect(ctrl2.state.activePresetId, 'ptc');
      expect(ctrl2.state.activePermissionId, 'auto');
      expect(ctrl2.state.planMode, isTrue);
      expect(ctrl2.state.teamMode, isTrue);

      // Cold restart 2: without preloadedInitialPrefs (async loadPrefs path).
      GrassBagController.preloadedInitialPrefs = null;
      GrassBagController.preloadedInitialHosts = null;
      GrassBagController.preloadedInitialHostContexts = null;
      GrassBagController.preloadedInitialStartupSnapshot = null;

      final container3 = ProviderContainer();
      addTearDown(container3.dispose);
      final ctrl3 = container3.read(appProvider.notifier);
      await _waitUntil(() => ctrl3.state.hosts.any((h) => h.id == hostId));
      await ctrl3.switchHost(hostId, awaitConnect: true);
      await _waitUntil(() =>
          ctrl3.state.isDshConnected &&
          ctrl3.state.modelGroups.length == 2 &&
          ctrl3.state.presets.length == 3);

      ctrl3.startTemporaryChat(announce: false);
      expect(ctrl3.state.selectedModelProvider, 'anthropic');
      expect(ctrl3.state.selectedModelId, 'claude-sonnet-4');
      expect(ctrl3.state.selectedModelEffortId, 'high');
      expect(ctrl3.state.activePresetId, 'ptc');
      expect(ctrl3.state.activePermissionId, 'auto');
      expect(ctrl3.state.planMode, isTrue);
      expect(ctrl3.state.teamMode, isTrue);
  });

  test('Cold-start startupSnapshot and async SharedPreferences hydration never overwrite fresh Temporary Chat edits', () async {
    // Seed disk with older Temporary Chat prefs + ordinary startupSnapshot.
    await GrassBagStorage.instance.savePrefs({
      'activeHostId': 'local',
      'temporaryChatConfigs': {
        'local': {
          'presetId': 'standard',
          'permissionId': 'workspace-write',
          'planMode': false,
          'teamMode': false,
        },
      },
    });
    await GrassBagStorage.instance.saveStartupSnapshot({
      'local': {
        'hostOrigin': 'local',
        'activePresetId': 'standard',
        'activePermissionId': 'workspace-write',
        'planMode': false,
        'sessions': const <Map<String, dynamic>>[],
        'workspaces': const <Map<String, dynamic>>[],
        'activeWorkspace': '',
      },
    });

    // Boot WITHOUT preloadedInitialPrefs so `_hydrateFromStorageAndNative()` runs asynchronously.
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);

    // Immediately enter Temporary Chat and change planMode + teamMode before async hydration settles.
    ctrl.startTemporaryChat(announce: false);
    expect(await ctrl.setPlanMode(true), isTrue);
    expect(await ctrl.setTeamMode(true), isTrue);

    // Let async storage/startupSnapshot hydration complete.
    await Future<void>.delayed(const Duration(milliseconds: 300));

    // User's fresh Temporary Chat edits must NOT be clobbered by stale disk prefs or startupSnapshot!
    expect(ctrl.state.isTemporaryChat, isTrue);
    expect(ctrl.state.planMode, isTrue);
    expect(ctrl.state.teamMode, isTrue);
  });

  test('Per-host Temporary Chat configs stay isolated across hosts and survive same-host reconnect', () async {
      final hostA = _TempConfigMockHost(defaultPermission: 'workspace-write', defaultPreset: 'standard');
      final hostB = _TempConfigMockHost(defaultPermission: 'workspace-write', defaultPreset: 'standard');
      await hostA.start();
      await hostB.start();
      addTearDown(hostA.stop);
      addTearDown(hostB.stop);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      final hA = ctrl.addRemoteHost(
        'http://127.0.0.1:${hostA.port}/?token=tok-a',
        name: 'HostA',
        autoProbe: false,
        silent: true,
      )!;
      final hB = ctrl.addRemoteHost(
        'http://127.0.0.1:${hostB.port}/?token=tok-b',
        name: 'HostB',
        autoProbe: false,
        silent: true,
      )!;

      // Configure Host A's Temporary Chat.
      await ctrl.switchHost(hA.id, awaitConnect: true);
      await _waitUntil(() => ctrl.state.isDshConnected && ctrl.state.presets.length == 3);
      ctrl.startTemporaryChat(announce: false);
      await ctrl.setPreset('minimal');
      await ctrl.setPermission('read-only');
      await ctrl.setPlanMode(true);
      await ctrl.setTeamMode(false);

      // Configure Host B's Temporary Chat differently.
      await ctrl.switchHost(hB.id, awaitConnect: true);
      await _waitUntil(() => ctrl.state.isDshConnected && ctrl.state.presets.length == 3);
      ctrl.startTemporaryChat(announce: false);
      await ctrl.setPreset('ptc');
      await ctrl.setPermission('auto');
      await ctrl.setPlanMode(false);
      await ctrl.setTeamMode(true);

      // Same-host reconnect on Host B while in Temporary Chat must preserve Host B's Temporary Chat configs!
      await ctrl.switchHost(hB.id, awaitConnect: true);
      await _waitUntil(() => ctrl.state.isDshConnected && ctrl.state.presets.length == 3);
      expect(ctrl.state.isTemporaryChat, isTrue);
      expect(ctrl.state.activePresetId, 'ptc');
      expect(ctrl.state.activePermissionId, 'auto');
      expect(ctrl.state.planMode, isFalse);
      expect(ctrl.state.teamMode, isTrue);

      // Switch back to Host A and enter Temporary Chat -> Host A's own configs restore!
      await ctrl.switchHost(hA.id, awaitConnect: true);
      await _waitUntil(() => ctrl.state.isDshConnected && ctrl.state.presets.length == 3);
      ctrl.startTemporaryChat(announce: false);
      expect(ctrl.state.activePresetId, 'minimal');
      expect(ctrl.state.activePermissionId, 'read-only');
      expect(ctrl.state.planMode, isTrue);
      expect(ctrl.state.teamMode, isFalse);
  });
}
