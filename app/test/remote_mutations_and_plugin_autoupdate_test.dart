import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui/sdui/schemastery_form.dart';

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

  group('Remote PC Mutations, Secret Preservation & Plugin Auto-Update Regression Tests', () {
    setUp(() {
      final prev = HttpOverrides.current;
      HttpOverrides.global = LoopbackHttpOverrides();
      addTearDown(() => HttpOverrides.global = prev);
    });

    test(
      'parseDshSettingsNamespaces preserves DSH 0.3.0 {path, set} redacted secrets across Schemastery mutations',
      () {
        final parsed = parseDshSettingsNamespaces({
          'namespaces': [
            {
              'ns': 'web-deepseek-api',
              'revision': 5,
              'writable': true,
              'schema': {
                'type': 'dict',
                'dict': {
                  'apiKey': {'type': 'string'},
                  'timeoutMs': {'type': 'number'},
                },
              },
              'value': {
                'apiKey': '',
                'timeoutMs': 10000,
              },
              'secrets': [
                {
                  'path': ['apiKey'],
                  'set': true,
                },
              ],
            },
          ],
        });
        expect(parsed, hasLength(1));
        expect(parsed.single.secrets, contains('apiKey'));

        // Changing timeoutMs without touching the redacted apiKey must NOT emit an op overwriting apiKey with ""!
        final ops = computeSchemasteryMutationOps(
          parsed.single.value,
          {'apiKey': '', 'timeoutMs': 15000},
          secretPaths: parsed.single.secrets.toSet(),
        );
        expect(
          ops.any((op) => (op['path'] as List?)?.contains('apiKey') == true),
          isFalse,
        );
        expect(ops, [
          {
            'op': 'set',
            'path': ['timeoutMs'],
            'value': 15000,
          },
        ]);
      },
    );

    test(
      'AppReleaseInfo parses grassbag-pc-gbridge-v1 version & sha256 and dsh-gbridge.tgz download URL',
      () {
        const fakeSha = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
        final info = AppReleaseInfo.fromGitHubReleaseJson({
          'tag_name': 'v1.5.0',
          'name': 'GrassBag v1.5.0',
          'body': '## Release\n<!-- grassbag-pc-gbridge-v1 version=0.2.12 sha256=$fakeSha -->',
          'assets': [
            {
              'name': 'grassbag-v1.5.0-arm64-v8a.apk',
              'state': 'uploaded',
              'browser_download_url': 'https://github.com/moduqishi/grassbag/releases/download/v1.5.0/app.apk',
            },
            {
              'name': 'dsh-gbridge.tgz',
              'state': 'uploaded',
              'browser_download_url': 'https://github.com/moduqishi/grassbag/releases/download/v1.5.0/dsh-gbridge.tgz',
            },
            {
              'name': 'SHA256SUMS.txt',
              'state': 'uploaded',
              'browser_download_url': 'https://github.com/moduqishi/grassbag/releases/download/v1.5.0/SHA256SUMS.txt',
            },
          ],
        });
        expect(info, isNotNull);
        expect(info!.gbridgeVersion, '0.2.12');
        expect(info.gbridgeSha256, fakeSha);
        expect(info.gbridgeDownloadUrl, contains('dsh-gbridge.tgz'));
      },
    );

    test(
      'remote PC active session switches permission without global settings write (even when permission settings is 422 read-only), handles plugin ChangeResult failure, and runs plugin auto-updates',
      () async {
        GrassBagController.allowLoopbackRemoteForTest = true;

        final sessionPermCalls = <(String, String)>[];
        var globalPermWrites = 0;
        var defaultPermOnHost = 'workspace-write';
        var allowGlobalPermWrite = false;
        var failNextPluginToggle = true;
        var demoPluginVersion = '1.0.0';
        var demoPluginEnabled = true;
        var autoUpdateApplyCount = 0;

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((req) async {
          final path = req.uri.path;
          if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
            final ws = await WebSocketTransformer.upgrade(req);
            ws.add(jsonEncode({
              'op': 'welcome',
              'bootId': 'boot-pc-mut-1',
              'currentSeq': 1,
              'resumed': false,
              'heartbeatMs': 20000,
              'pendingInteractions': const [],
            }));
            ws.listen((_) {}, onDone: () {});
            return;
          }

          final rawText = await utf8.decoder.bind(req).join();
          final body = rawText.trim().isEmpty
              ? const <String, dynamic>{}
              : Map<String, dynamic>.from(jsonDecode(rawText) as Map);

          void reply(int status, Map<String, dynamic> data) {
            req.response
              ..statusCode = status
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(data))
              ..close();
          }

          if (path == '/gbridge/v1/capabilities' || path == '/gbridge/v1/bootstrap') {
            final caps = {
              'v': 1,
              'bridgeVersion': '0.2.11',
              'bridgeMode': 'lan',
              'dshVersion': '0.3.0-rc.2',
              'bootId': 'boot-pc-mut-1',
              'host': {
                'name': 'TestMac',
                'platform': 'darwin',
                'arch': 'arm64',
                'isLocalAndroid': false,
              },
              'transport': {'wsPath': '/gbridge/v1/stream'},
              'domains': {
                'chat': {
                  'ok': true,
                  'features': ['steer', 'queue', 'commands'],
                },
                'plugins': {
                  'ok': true,
                  'features': ['bundles', 'install', 'autoUpdate'],
                },
                'settings': {
                  'ok': true,
                  'features': ['schemastery', 'presets', 'models'],
                },
                'webTicket': {'ok': false, 'clientModulesMounted': true},
              },
              'endpointsCount': 42,
              'peerReady': true,
            };
            if (path.endsWith('/capabilities')) {
              reply(200, caps);
            } else {
              reply(200, {
                'v': 1,
                'capabilities': caps,
                'sessions': {
                  'items': [
                    {
                      'id': 'pc-sess-1',
                      'title': '远程电脑对话',
                      'updatedAt': DateTime.now().millisecondsSinceEpoch,
                    },
                  ],
                },
                'workspaces': {'workspaces': const []},
                'models': {
                  'catalog': {
                    'groups': [
                      {
                        'id': 'deepseek',
                        'name': 'DeepSeek',
                        'models': [
                          {'id': 'deepseek-chat', 'name': 'DeepSeek V3'},
                        ],
                      },
                    ],
                  },
                },
                'account': {'state': null},
              });
            }
            return;
          }

          if (path == '/gbridge/v1/sessions/pc-sess-1/turns') {
            reply(200, {
              'v': 1,
              'turns': [
                {
                  'turnId': 't-1',
                  'status': 'completed',
                  'userMessage': {'id': 'u-1', 'text': '你好'},
                  'assistantText': '你好！',
                  'steps': const [],
                },
              ],
            });
            return;
          }

          if (path == '/gbridge/v1/sessions/pc-sess-1/permission' && req.method == 'PUT') {
            final preset = body['preset']?.toString() ?? '';
            sessionPermCalls.add(('pc-sess-1', preset));
            reply(200, {
              'v': 1,
              'ok': true,
              'kind': 'success',
              'sessionId': 'pc-sess-1',
              'preset': preset,
            });
            return;
          }

          if (path == '/gbridge/v1/permissions/catalog') {
            reply(200, {
              'v': 1,
              'catalog': {
                'defaultPreset': defaultPermOnHost,
                'options': [
                  {'value': 'read-only', 'name': '只读模式'},
                  {'value': 'workspace-write', 'name': '工作区内修改'},
                  {'value': 'auto', 'name': '自动模式'},
                  {'value': 'danger-full-access', 'name': '完全权限'},
                ],
              },
            });
            return;
          }

          if (path == '/gbridge/v1/settings/schema') {
            reply(200, {
              'v': 1,
              'description': {
                'writable': true,
                'namespaces': [
                  {
                    'ns': 'permission',
                    'revision': 1,
                    'writable': true,
                    'value': {'defaultPreset': defaultPermOnHost},
                  },
                ],
              },
            });
            return;
          }

          if (path == '/gbridge/v1/settings' && req.method == 'PATCH') {
            if (body['ns'] == 'permission') {
              globalPermWrites++;
              if (!allowGlobalPermWrite) {
                reply(422, {
                  'error': {
                    'code': 'dsh/settings_overlay',
                    'message': 'permission overridden by host CLI flag',
                  },
                });
                return;
              }
              final patch = body['patch'] as Map?;
              if (patch?['defaultPreset'] is String) {
                defaultPermOnHost = patch!['defaultPreset'] as String;
              }
              reply(200, {
                'v': 1,
                'result': {
                  'revision': 2,
                  'value': {'defaultPreset': defaultPermOnHost},
                },
              });
              return;
            }
          }

          if (path == '/gbridge/v1/plugins/bundles' && req.method == 'GET') {
            reply(200, {
              'v': 1,
              'bundles': [
                {
                  'name': 'dsh-plugin-demo',
                  'version': demoPluginVersion,
                  'installed': true,
                  'enabled': demoPluginEnabled,
                  'availability': 'profile',
                  'removable': true,
                  'update': 'registry',
                },
              ],
            });
            return;
          }

          if (path == '/gbridge/v1/plugins/entries') {
            reply(200, {'v': 1, 'entries': const []});
            return;
          }

          if (path == '/gbridge/v1/plugins/bundles/dsh-plugin-demo' && req.method == 'PATCH') {
            if (failNextPluginToggle) {
              failNextPluginToggle = false;
              reply(200, {
                'v': 1,
                'result': {
                  'application': 'failed',
                  'error': 'HMR reload conflict in demo plugin',
                },
              });
              return;
            }
            demoPluginEnabled = body['enabled'] == true;
            reply(200, {
              'v': 1,
              'result': {'application': 'applied'},
            });
            return;
          }

          if (path == '/gbridge/v1/system/plugin-updates' && req.method == 'GET') {
            final hasUp = demoPluginVersion != '1.3.0';
            reply(200, {
              'v': 1,
              'phase': 'idle',
              'autoUpdateBridge': true,
              'autoUpdatePlugins': true,
              'selfUpdateSupported': true,
              'registryUpdateSupported': true,
              'hostIdle': true,
              'bridgeUpdate': {
                'currentVersion': '0.2.11',
                'latestVersion': '0.2.11',
                'updateAvailable': false,
              },
              'pluginUpdates': [
                {
                  'name': 'dsh-plugin-demo',
                  'currentVersion': demoPluginVersion,
                  'latestVersion': '1.3.0',
                  'updateAvailable': hasUp,
                  'enabled': demoPluginEnabled,
                },
              ],
              'totalUpdatesAvailable': hasUp ? 1 : 0,
            });
            return;
          }

          if (path == '/gbridge/v1/system/plugin-updates/apply' && req.method == 'POST') {
            autoUpdateApplyCount++;
            demoPluginVersion = '1.3.0';
            reply(200, {
              'v': 1,
              'ok': true,
              'bridge': {'ok': true, 'upToDate': true},
              'plugins': [
                {
                  'name': 'dsh-plugin-demo',
                  'fromVersion': '1.0.0',
                  'toVersion': '1.3.0',
                  'ok': true,
                  'application': 'applied',
                },
              ],
            });
            return;
          }

          reply(200, {'v': 1});
        });

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        await Future<void>.delayed(const Duration(milliseconds: 60));

        final host = ctrl.addRemoteHost(
          'http://127.0.0.1:${server.port}/?token=test-tok',
          name: 'OfficeMac',
          autoProbe: false,
          silent: true,
        )!;
        await ctrl.switchHost(host.id, awaitConnect: true);

        final deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          if (ctrl.state.isDshConnected &&
              ctrl.state.sessions.any((s) => s.id == 'pc-sess-1') &&
              ctrl.state.plugins.any((p) => p.id == 'dsh-plugin-demo')) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        expect(ctrl.state.isDshConnected, isTrue);

        ctrl.selectSession('pc-sess-1', includeWorkbench: false);
        while (ctrl.state.loadingSession && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(ctrl.state.activeSessionId, 'pc-sess-1');

        // 1. Remote PC active session permission switch goes directly to PUT /sessions/:id/permission
        // WITHOUT writing global permission settings (which would fail with 422 overlay)!
        await ctrl.setConversationPermission('read-only');
        expect(globalPermWrites, 0);
        expect(sessionPermCalls, [('pc-sess-1', 'read-only')]);
        expect(ctrl.state.activePermissionId, 'read-only');

        // 2. Settings -> General `setDefaultPermission` updates default permission WITHOUT clobbering active session's 'read-only'!
        allowGlobalPermWrite = true;
        final defOk = await ctrl.setDefaultPermission('danger-full-access');
        expect(defOk, isTrue);
        expect(globalPermWrites, 1);
        expect(ctrl.state.activePermissionId, 'read-only');
        expect(
          ctrl.state.effectivePermissionTiers
              .firstWhere((t) => t.id == 'danger-full-access')
              .isDefault,
          isTrue,
        );

        // 3. Blank home allows staging 'auto' for the next new conversation without writing host default!
        ctrl.startNewChat();
        expect(ctrl.state.activeSessionId, isNull);
        await ctrl.setConversationPermission('auto');
        expect(ctrl.state.activePermissionId, 'auto');
        expect(ctrl.state.pendingChatPermission?.draft, isTrue);
        expect(globalPermWrites, 1); // unchanged!

        // 4. Plugin toggle rolls back when DSH ChangeResult returns `application: 'failed'`
        expect(
          ctrl.state.plugins.singleWhere((p) => p.id == 'dsh-plugin-demo').enabled,
          isTrue,
        );
        await ctrl.togglePlugin('dsh-plugin-demo');
        expect(
          ctrl.state.plugins.singleWhere((p) => p.id == 'dsh-plugin-demo').enabled,
          isTrue,
          reason: 'failed ChangeResult must roll back optimistic switch',
        );

        // 5. Plugin auto-update check detects 1.0.0 -> 1.3.0 and applies cleanly
        final foundUpdates = await ctrl.checkPluginUpdates(silent: true);
        expect(foundUpdates, 1);
        final beforeUpdate =
            ctrl.state.plugins.singleWhere((p) => p.id == 'dsh-plugin-demo');
        expect(beforeUpdate.updateAvailable, isTrue);
        expect(beforeUpdate.latestVersion, '1.3.0');

        final appliedOk = await ctrl.applyAllPluginUpdates(silent: true);
        expect(appliedOk, isTrue);
        expect(autoUpdateApplyCount, 1);
        final afterUpdate =
            ctrl.state.plugins.singleWhere((p) => p.id == 'dsh-plugin-demo');
        expect(afterUpdate.version, '1.3.0');
        expect(afterUpdate.updateAvailable, isFalse);
      },
    );
  });
}
