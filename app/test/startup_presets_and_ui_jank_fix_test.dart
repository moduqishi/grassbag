import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/onboarding/launch_splash_overlay.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

void _clearPreloadedStatics() {
  GrassBagController.preloadedInitialPrefs = null;
  GrassBagController.preloadedInitialHosts = null;
  GrassBagController.preloadedInitialHostContexts = null;
  GrassBagController.preloadedInitialStartupSnapshot = null;
}

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final sw = Stopwatch()..start();
  while (!predicate()) {
    if (sw.elapsed > timeout) {
      throw TimeoutException('Condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

class _PresetsAndStreamMockHost {
  _PresetsAndStreamMockHost({
    this.defaultPresetId = 'my-custom-architect',
    this.presetsGate,
    this.permissionsGate,
  });

  final String defaultPresetId;
  final Completer<void>? presetsGate;
  final Completer<void>? permissionsGate;

  late HttpServer server;
  int get port => server.port;

  final List<WebSocket> sockets = <WebSocket>[];
  final Completer<void> sessionSubscribed = Completer<void>();
  int presetsHits = 0;
  String? completedTurnText;

  List<Map<String, dynamic>> get _presetsPayload => <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'standard',
          'title': '标准',
          'description': '通用日常助手',
          'enabled': true,
          'isDefault': defaultPresetId == 'standard',
        },
        <String, dynamic>{
          'id': 'my-custom-architect',
          'title': '资深架构师',
          'description': '系统架构评审与性能优化',
          'enabled': true,
          'isDefault': defaultPresetId == 'my-custom-architect',
          'source': 'user',
        },
        <String, dynamic>{
          'id': 'reviewer',
          'title': '代码审查员',
          'description': '严格审查边界与并发问题',
          'enabled': true,
          'isDefault': defaultPresetId == 'reviewer',
          'source': 'user',
        },
      ];

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path;
      if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        sockets.add(ws);
        ws.listen(
          (raw) {
            try {
              final msg = jsonDecode(raw.toString());
              if (msg is Map && msg['op'] == 'hello') {
                final channels = msg['channels'];
                if (channels is List &&
                    channels.contains('session:sess-stream-1') &&
                    !sessionSubscribed.isCompleted) {
                  sessionSubscribed.complete();
                }
                ws.add(jsonEncode({
                  'op': 'welcome',
                  'v': 1,
                  'bootId': 'boot-presets-jank',
                  'serverSeq': 1,
                  'replayed': 0,
                  'gap': false,
                }));
              } else if (msg is Map &&
                  (msg['op'] == 'sub' || msg['op'] == 'subscribe') &&
                  msg['channel'] == 'session:sess-stream-1') {
                if (!sessionSubscribed.isCompleted) sessionSubscribed.complete();
              } else if (msg is Map && msg['op'] == 'ping') {
                ws.add(jsonEncode({'op': 'pong', 'id': msg['id']}));
              }
            } catch (_) {}
          },
          onDone: () => sockets.remove(ws),
        );
        return;
      }

      await utf8.decoder.bind(req).join();

      Future<void> replyJson(Map<String, dynamic> data, {int status = 200}) async {
        req.response.statusCode = status;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(data));
        await req.response.close();
      }

      final capabilitiesPayload = <String, dynamic>{
        'v': 1,
        'ok': true,
        'bridgeVersion': '0.2.1',
        'dshVersion': '1.0.0-test',
        'bootId': 'boot-presets-jank',
        'host': {'name': 'PerfHost', 'platform': 'darwin', 'arch': 'arm64'},
        'transport': {'wsPath': '/gbridge/v1/stream', 'coalesceMs': 16, 'replayCapacity': 200},
        'domains': {
          'chat': {'ok': true, 'features': ['ephemeral', 'ephemeralSessionModel']},
          'models': {'ok': true, 'features': ['catalog']},
          'settings': {'ok': true, 'features': ['schema', 'patch']},
          'presets': {'ok': true, 'features': ['list', 'select']},
          'permissions': {'ok': true, 'features': ['catalog']},
          'files': {'ok': true, 'features': ['workspaces']},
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
              'sessionId': 'sess-stream-1',
              'title': '性能优化会话',
              'updatedAt': DateTime.now().millisecondsSinceEpoch,
              'running': false,
              'workspaceId': 'ws-main',
              'workspaceName': 'grassbag',
            },
          ],
          'sessionsOk': true,
          'workspaces': [
            {
              'id': 'ws-main',
              'workspaceId': 'ws-main',
              'name': 'grassbag',
              'title': 'grassbag',
              'path': '/workspace/grassbag',
            },
          ],
        });
        return;
      }

      if (path == '/gbridge/v1/models') {
        await replyJson({
          'v': 1,
          'catalog': {
            'default': {'provider': 'deepseek', 'model': 'deepseek-chat', 'reasoningEffort': 'high'},
            'routableProviders': ['deepseek'],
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
                      'defaultEffort': 'high',
                      'efforts': [
                        {'id': 'low'},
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

      if (path == '/gbridge/v1/account') {
        await replyJson({'v': 1, 'fast': true, 'state': {'status': 'signed-in'}});
        return;
      }

      if (path == '/gbridge/v1/presets') {
        presetsHits++;
        if (presetsGate != null && !presetsGate!.isCompleted) {
          await presetsGate!.future;
        }
        await replyJson({
          'v': 1,
          'selectedDefault': defaultPresetId,
          'presets': _presetsPayload,
        });
        return;
      }

      if (path == '/gbridge/v1/permissions/catalog') {
        if (permissionsGate != null && !permissionsGate!.isCompleted) {
          await permissionsGate!.future;
        }
        await replyJson({
          'v': 1,
          'catalog': {
            'defaultPreset': 'workspace-write',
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
                'value': {'defaultPreset': 'workspace-write'},
                'writable': true,
              },
              {
                'ns': 'preset-registry',
                'value': {'selectedDefault': defaultPresetId},
                'writable': true,
              },
            ],
          },
        });
        return;
      }

      if (path == '/gbridge/v1/settings/manifest') {
        await replyJson({'v': 1, 'sections': [], 'dynamicOptions': {}});
        return;
      }

      if (path == '/gbridge/v1/sessions/sess-stream-1/turns' && req.method == 'GET') {
        await replyJson({
          'v': 1,
          'turns': completedTurnText == null
              ? const <Object>[]
              : <Map<String, dynamic>>[
                  <String, dynamic>{
                    'turnId': 'turn-burst-1',
                    'status': 'completed',
                    'userMessage': <String, dynamic>{'id': 'u-burst-1', 'text': '测试流式合帧'},
                    'assistantText': completedTurnText,
                    'steps': const <Object>[],
                  },
                ],
          'hasMore': false,
        });
        return;
      }

      if (path == '/gbridge/v1/sessions/sess-stream-1' && req.method == 'GET') {
        await replyJson({
          'v': 1,
          'session': {'id': 'sess-stream-1', 'title': '性能优化会话'},
          'turns': [],
          'hasMore': false,
        });
        return;
      }

      await replyJson({'v': 1, 'ok': true});
    });
  }

  void pushWsEvent(Map<String, dynamic> event) {
    final encoded = jsonEncode(event);
    for (final ws in List<WebSocket>.from(sockets)) {
      try {
        ws.add(encoded);
      } catch (_) {}
    }
  }

  Future<void> stop() async {
    for (final ws in List<WebSocket>.from(sockets)) {
      await ws.close();
    }
    sockets.clear();
    await server.close(force: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = LoopbackHttpOverrides();

  setUp(() {
    GrassBagController.allowLoopbackRemoteForTest = true;
    GrassBagStorage.instance.resetCacheForTest();
    _clearPreloadedStatics();
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() {
    GrassBagController.allowLoopbackRemoteForTest = false;
    GrassBagStorage.instance.resetCacheForTest();
    _clearPreloadedStatics();
  });

  test('Frame 0 cold start preloads full custom presets, teamMode, permissions, workspaces, and temp chat config BEFORE splash exit', () async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues(<String, Object>{
      'grassbag_app_prefs_v2': jsonEncode(<String, dynamic>{
        'isDark': true,
        'accent': 'moss',
        'glassTier': 'solid',
        'onboardingCompleted': true,
        'activeHostId': 'local',
        'temporaryChatConfigs': <String, dynamic>{
          'local': <String, dynamic>{
            'presetId': 'reviewer',
            'permissionId': 'read-only',
            'planMode': true,
            'teamMode': true,
            'model': <String, dynamic>{
              'provider': 'deepseek',
              'id': 'deepseek-chat',
              'name': 'DeepSeek Chat',
              'short': 'DeepSeek',
              'effortId': 'high',
              'effort': '高',
            },
          },
        },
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
      ]),
      'grassbag_host_contexts_v1': jsonEncode(<String, dynamic>{
        'local': <String, dynamic>{
          'lastHostOrigin': 'local',
          'lastWorkspace': 'ws-main',
        },
      }),
      'grassbag_startup_snapshot_v1': jsonEncode(<String, dynamic>{
        'local': <String, dynamic>{
          'v': 4,
          'origin': 'local',
          'updatedAtMs': nowMs,
          'sessions': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'sess-1',
              'title': '上次会话',
              'updatedAt': nowMs,
              'workspaceId': 'ws-main',
              'workspaceName': 'grassbag',
            },
          ],
          'workspaces': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'ws-main',
              'name': 'grassbag',
              'path': '/workspace/grassbag',
              'explicit': true,
              'sessionCount': 1,
            },
          ],
          'activeWorkspace': 'ws-main',
          'modelGroups': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'deepseek',
              'name': 'DeepSeek',
              'routable': true,
              'models': <Map<String, dynamic>>[
                <String, dynamic>{
                  'id': 'deepseek-chat',
                  'name': 'DeepSeek Chat',
                },
              ],
            },
          ],
          'routableProviders': <String>['deepseek'],
          'activeModelProvider': 'deepseek',
          'activeModelId': 'deepseek-chat',
          'modelName': 'DeepSeek Chat',
          'modelShort': 'DeepSeek',
          'modelEffortId': 'high',
          'modelEffort': '高',
          'accountSignedIn': true,
          'activePermissionId': 'workspace-write',
          'activePresetId': 'my-custom-architect',
          'planMode': true,
          'teamMode': true,
          'presets': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'standard',
              'name': '标准',
              'desc': '通用日常助手',
              'enabled': true,
              'isDefault': false,
            },
            <String, dynamic>{
              'id': 'my-custom-architect',
              'name': '资深架构师',
              'desc': '系统架构评审与性能优化',
              'enabled': true,
              'isDefault': true,
              'source': 'user',
            },
            <String, dynamic>{
              'id': 'reviewer',
              'name': '代码审查员',
              'desc': '严格审查边界与并发问题',
              'enabled': true,
              'isDefault': false,
              'source': 'user',
            },
          ],
          'permissionTiers': <Map<String, dynamic>>[
            <String, dynamic>{'id': 'read-only', 'name': '只读', 'desc': '只读', 'risky': false, 'isDefault': false},
            <String, dynamic>{'id': 'workspace-write', 'name': '工作区写入', 'desc': '写入', 'risky': false, 'isDefault': true},
            <String, dynamic>{'id': 'danger-full-access', 'name': '完全访问', 'desc': '全部', 'risky': true, 'isDefault': false},
          ],
        },
      }),
    });

    final bundle = await GrassBagStorage.instance.preloadStartupBundle();
    GrassBagController.preloadedInitialPrefs = bundle.prefs;
    GrassBagController.preloadedInitialHosts = bundle.savedHosts;
    GrassBagController.preloadedInitialHostContexts = bundle.hostContexts;
    GrassBagController.preloadedInitialStartupSnapshot = bundle.startupSnapshot;

    final container = ProviderContainer();
    addTearDown(container.dispose);

    // Frame 0 synchronous state BEFORE any async network/container boot!
    final frame0 = container.read(appProvider);
    expect(identical(frame0.presets, kPresetOptions), isFalse);
    expect(frame0.presets.map((p) => p.id), containsAll(['standard', 'my-custom-architect', 'reviewer']));
    expect(frame0.activePresetId, 'my-custom-architect');
    expect(frame0.activePreset.name, '资深架构师');
    expect(identical(frame0.permissionTiers, kPermissionTiers), isFalse);
    expect(frame0.activePermissionId, 'workspace-write');
    expect(frame0.planMode, isTrue);
    expect(frame0.teamMode, isTrue);
    expect(frame0.activeWorkspace, 'ws-main');
    expect(frame0.modelGroups, isNotEmpty);

    // Wait for local storage hydration to settle, then verify Temporary Chat restores its
    // saved custom preset/permission/planMode/teamMode immediately without waiting for network!
    await _waitUntil(() => container.read(appProvider).startupStorageHydrated);
    final ctrl = container.read(appProvider.notifier);
    ctrl.startTemporaryChat(announce: false);
    final tempState = container.read(appProvider);
    expect(tempState.isTemporaryChat, isTrue);
    expect(tempState.activePresetId, 'reviewer');
    expect(tempState.activePreset.name, '代码审查员');
    expect(tempState.activePermissionId, 'read-only');
    expect(tempState.planMode, isTrue);
    expect(tempState.teamMode, isTrue);
  });

  test('switchHost & live connect preserve cached presets with ZERO flicker and unchanged refreshPresets emits 0 updates', () async {
    final host = _PresetsAndStreamMockHost(defaultPresetId: 'my-custom-architect');
    await host.start();
    addTearDown(host.stop);

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    const hostId = 'remote-perf-1';
    final hostOrigin = 'http://127.0.0.1:${host.port}';

    SharedPreferences.setMockInitialValues(<String, Object>{
      'grassbag_app_prefs_v2': jsonEncode(<String, dynamic>{
        'onboardingCompleted': true,
        'activeHostId': hostId,
      }),
      'grassbag_saved_hosts_v2': jsonEncode(<Map<String, dynamic>>[
        <String, dynamic>{
          'id': hostId,
          'isLocal': false,
          'name': 'PerfHost',
          'address': hostOrigin,
          'url': hostOrigin,
          'token': 'perf-tok',
          'latency': '2ms',
          'online': true,
          'bridged': true,
        },
      ]),
      'grassbag_startup_snapshot_v1': jsonEncode(<String, dynamic>{
        hostId: <String, dynamic>{
          'v': 4,
          'origin': hostOrigin,
          'updatedAtMs': nowMs,
          'activePresetId': 'my-custom-architect',
          'activePermissionId': 'workspace-write',
          'presets': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'standard',
              'name': '标准',
              'desc': '通用日常助手',
              'enabled': true,
              'isDefault': false,
            },
            <String, dynamic>{
              'id': 'my-custom-architect',
              'name': '资深架构师',
              'desc': '系统架构评审与性能优化',
              'enabled': true,
              'isDefault': true,
              'source': 'user',
            },
            <String, dynamic>{
              'id': 'reviewer',
              'name': '代码审查员',
              'desc': '严格审查边界与并发问题',
              'enabled': true,
              'isDefault': false,
              'source': 'user',
            },
          ],
        },
      }),
    });

    final bundle = await GrassBagStorage.instance.preloadStartupBundle();
    GrassBagController.preloadedInitialPrefs = bundle.prefs;
    GrassBagController.preloadedInitialHosts = bundle.savedHosts;
    GrassBagController.preloadedInitialHostContexts = bundle.hostContexts;
    GrassBagController.preloadedInitialStartupSnapshot = bundle.startupSnapshot;

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final seenPresetIds = <String>[];
    final sawPlaceholderPresets = <bool>[];
    container.listen<GrassBagAppState>(appProvider, (_, next) {
      seenPresetIds.add(next.activePresetId);
      sawPlaceholderPresets.add(identical(next.presets, kPresetOptions));
    }, fireImmediately: true);

    final ctrl = container.read(appProvider.notifier);
    await ctrl.switchHost(hostId, awaitConnect: true);
    await _waitUntil(() =>
        ctrl.state.isDshConnected &&
        ctrl.state.initialDomainsHydrated &&
        ctrl.state.presets.length == 3);

    // Preset must NEVER drop back to 'standard' or placeholder `kPresetOptions` during connect!
    expect(seenPresetIds.every((id) => id == 'my-custom-architect'), isTrue,
        reason: 'activePresetId flickered during connect: $seenPresetIds');
    expect(sawPlaceholderPresets.every((isPlaceholder) => !isPlaceholder), isTrue,
        reason: 'presets reset to kPresetOptions during connect');

    // Silent refresh with unchanged server presets must emit 0 state updates!
    var postSettledEmits = 0;
    final sub = container.listen<GrassBagAppState>(appProvider, (_, __) {
      postSettledEmits++;
    });
    addTearDown(sub.close);

    final hitsBefore = host.presetsHits;
    await ctrl.refreshPresets(silent: true);
    expect(host.presetsHits, greaterThan(hitsBefore));
    expect(postSettledEmits, 0,
        reason: 'Unchanged refreshPresets() should not trigger redundant state notifications');
  });

  test('Cold non-cached startup holds initialDomainsHydrated until presets & permissions finish, and splash gate waits for startupStorageHydrated', () async {
    final presetsGate = Completer<void>();
    final permsGate = Completer<void>();
    final host = _PresetsAndStreamMockHost(
      defaultPresetId: 'my-custom-architect',
      presetsGate: presetsGate,
      permissionsGate: permsGate,
    );
    await host.start();
    addTearDown(host.stop);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);

    final added = ctrl.addRemoteHost(
      'http://127.0.0.1:${host.port}/?token=cold-tok',
      name: 'ColdHost',
      autoProbe: false,
      silent: true,
    )!;
    unawaited(ctrl.switchHost(added.id, awaitConnect: true));

    // Wait until /presets is in flight (bootstrap + models have already completed).
    await _waitUntil(() => host.presetsHits >= 1);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    // While /presets and /permissions/catalog are still in flight, splash MUST NOT see
    // initialDomainsHydrated == true yet!
    expect(ctrl.state.initialDomainsHydrated, isFalse);
    expect(
      GrassBagAppGate.isStartupHydrationSettled(ctrl.state, isAndroidOverride: false),
      isFalse,
    );

    presetsGate.complete();
    permsGate.complete();

    await _waitUntil(() => ctrl.state.initialDomainsHydrated);
    expect(ctrl.state.activePresetId, 'my-custom-architect');
    expect(ctrl.state.activePreset.name, '资深架构师');
    expect(ctrl.state.activePermissionId, 'workspace-write');
    expect(
      GrassBagAppGate.isStartupHydrationSettled(ctrl.state, isAndroidOverride: false),
      isTrue,
    );

    // Verify splash readiness gate blocks when preloadedInitialPrefs is present and
    // startupStorageHydrated is still false.
    GrassBagController.preloadedInitialPrefs = <String, dynamic>{'onboardingCompleted': true};
    final unhydratedStorageState = ctrl.state.copyWith(startupStorageHydrated: false);
    expect(
      GrassBagAppGate.isStartupHydrationSettled(unhydratedStorageState, isAndroidOverride: false),
      isFalse,
    );
    expect(
      GrassBagAppGate.isStartupHydrationSettled(
        unhydratedStorageState.copyWith(startupStorageHydrated: true),
        isAndroidOverride: false,
      ),
      isTrue,
    );
  });

  test('Storage deduplicates identical startup snapshots and offline history writes', () async {
    final snap = <String, dynamic>{
      'local': <String, dynamic>{
        'v': 4,
        'origin': 'local',
        'activePresetId': 'my-custom-architect',
        'presets': <Map<String, dynamic>>[
          <String, dynamic>{'id': 'my-custom-architect', 'name': '资深架构师', 'enabled': true},
        ],
      },
    };
    await GrassBagStorage.instance.saveStartupSnapshot(snap);
    expect(GrassBagStorage.instance.debugStartupSnapshotWriteCountForTest, 1);

    // Re-saving identical content must be skipped (0 extra disk/IPC writes).
    await GrassBagStorage.instance.saveStartupSnapshot(snap);
    expect(GrassBagStorage.instance.debugStartupSnapshotWriteCountForTest, 1);

    // Mutating content writes once more.
    await GrassBagStorage.instance.saveStartupSnapshot(<String, dynamic>{
      'local': <String, dynamic>{
        'v': 4,
        'origin': 'local',
        'activePresetId': 'reviewer',
        'presets': <Map<String, dynamic>>[
          <String, dynamic>{'id': 'reviewer', 'name': '代码审查员', 'enabled': true},
        ],
      },
    });
    expect(GrassBagStorage.instance.debugStartupSnapshotWriteCountForTest, 2);

    final offline = <String, dynamic>{
      'local': <String, dynamic>{
        'savedAt': 1000,
        'sessions': <String, dynamic>{
          's1': <String, dynamic>{'id': 's1', 'title': 'T1', 'turns': const <dynamic>[]},
        },
      },
    };
    await GrassBagStorage.instance.saveOfflineHistory(offline);
    expect(GrassBagStorage.instance.debugOfflineHistoryWriteCountForTest, 1);
    await GrassBagStorage.instance.saveOfflineHistory(offline);
    expect(GrassBagStorage.instance.debugOfflineHistoryWriteCountForTest, 1);
  });

  test('High-frequency WS streaming deltas coalesce notifications without losing tokens', () async {
    final host = _PresetsAndStreamMockHost();
    await host.start();
    addTearDown(host.stop);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);

    final added = ctrl.addRemoteHost(
      'http://127.0.0.1:${host.port}/?token=stream-tok',
      name: 'StreamHost',
      autoProbe: false,
      silent: true,
    )!;
    await ctrl.switchHost(added.id, awaitConnect: true);
    await _waitUntil(() => ctrl.state.isDshConnected && host.sockets.isNotEmpty);

    ctrl.selectSession('sess-stream-1');
    await _waitUntil(() => ctrl.state.activeSessionId == 'sess-stream-1' && !ctrl.state.loadingSession);
    await host.sessionSubscribed.future.timeout(const Duration(seconds: 3));

    var streamEmits = 0;
    final sub = container.listen<GrassBagAppState>(appProvider, (prev, next) {
      if (prev?.turns != next.turns) {
        streamEmits++;
      }
    });
    addTearDown(sub.close);

    // Start turn + burst 24 rapid deltas within a single coalescing window.
    var seq = 2;
    host.pushWsEvent({
      'op': 'event',
      'v': 1,
      'seq': seq++,
      'channel': 'session:sess-stream-1',
      'type': 'turn.start',
      'data': {
        'sessionId': 'sess-stream-1',
        'turnId': 'turn-burst-1',
        'userMessage': {'id': 'u-burst-1', 'text': '测试流式合帧'},
      },
    });
    final expectedBuf = StringBuffer();
    for (var i = 0; i < 24; i++) {
      final chunk = '块$i ';
      expectedBuf.write(chunk);
      host.pushWsEvent({
        'op': 'delta',
        'v': 1,
        'seq': seq++,
        'channel': 'session:sess-stream-1',
        'type': 'turn.delta',
        'data': {
          'sessionId': 'sess-stream-1',
          'turnId': 'turn-burst-1',
          'chunk': {'type': 'text', 'delta': chunk},
        },
      });
    }
    // Wait for coalescing timer to flush all 24 chunks, then send turn.completed.
    host.completedTurnText = expectedBuf.toString();
    await _waitUntil(() =>
        ctrl.state.turns.isNotEmpty &&
        ctrl.state.turns.last.assistantText == expectedBuf.toString());
    host.pushWsEvent({
      'op': 'event',
      'v': 1,
      'seq': seq++,
      'channel': 'session:sess-stream-1',
      'type': 'turn.completed',
      'data': {
        'sessionId': 'sess-stream-1',
        'turnId': 'turn-burst-1',
        'status': 'completed',
      },
    });

    await _waitUntil(() =>
        ctrl.state.turns.isNotEmpty &&
        ctrl.state.turns.last.status == 'completed' &&
        ctrl.state.turns.last.assistantText == expectedBuf.toString());

    // 24 rapid deltas + turn.start + turn.done must be coalesced into far fewer emissions!
    expect(streamEmits, lessThan(12),
        reason: '24 burst deltas should coalesce into <12 UI emissions, got $streamEmits');
    expect(ctrl.state.turns.last.assistantText, expectedBuf.toString());
  });

  testWidgets('GrassBagShell renders preloaded custom presets and animates IME insets with zero overflow or ticker leaks', (tester) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues(<String, Object>{
      'grassbag_app_prefs_v2': jsonEncode(<String, dynamic>{
        'isDark': true,
        'accent': 'moss',
        'glassTier': 'solid',
        'onboardingCompleted': true,
        'activeHostId': 'local',
      }),
      'grassbag_startup_snapshot_v1': jsonEncode(<String, dynamic>{
        'local': <String, dynamic>{
          'v': 4,
          'origin': 'local',
          'updatedAtMs': nowMs,
          'activePresetId': 'my-custom-architect',
          'presets': <Map<String, dynamic>>[
            <String, dynamic>{'id': 'standard', 'name': '标准', 'enabled': true, 'isDefault': false},
            <String, dynamic>{'id': 'my-custom-architect', 'name': '资深架构师', 'enabled': true, 'isDefault': true},
          ],
          'sessions': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 's-ui-1',
              'title': '流畅度测试',
              'updatedAt': nowMs,
            },
          ],
        },
      }),
    });

    final bundle = (await tester.runAsync(
      () => GrassBagStorage.instance.preloadStartupBundle(),
    ))!;
    GrassBagController.preloadedInitialPrefs = bundle.prefs;
    GrassBagController.preloadedInitialHosts = bundle.savedHosts;
    GrassBagController.preloadedInitialHostContexts = bundle.hostContexts;
    GrassBagController.preloadedInitialStartupSnapshot = bundle.startupSnapshot;

    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.view.resetViewInsets();
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.moss, Brightness.dark).toMaterialTheme(),
          home: const GrassBagShell(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // Seed several turns so both `_TurnHighlightBox` and `_ChatTurnScrubberRail` mount.
    final ctrl = container.read(appProvider.notifier);
    ctrl.state = ctrl.state.copyWith(
      activeSessionId: 's-ui-1',
      turns: List<NormalizedTurn>.generate(
        8,
        (i) => NormalizedTurn(
          turnId: 'turn-$i',
          seqStart: (i + 1) * 10,
          seqEnd: (i + 1) * 10 + 5,
          status: 'completed',
          userMessage: NormalizedUserMessage(id: 'u-$i', text: '问题 #$i'),
          assistantText: '这是第 $i 轮回复内容，验证列表项与右侧滚动刻度条流畅渲染。',
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // Simulate IME opening and closing across frames (drives `_ImeMotionScope.insetNotifier`).
    for (final inset in <double>[0, 300, 600, 900, 600, 300, 0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      await tester.pump(const Duration(milliseconds: 16));
    }

    expect(tester.takeException(), isNull);
    expect(container.read(appProvider).activePreset.name, '资深架构师');

    // Clean unmount verifies zero leaked tickers or pending animations.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
