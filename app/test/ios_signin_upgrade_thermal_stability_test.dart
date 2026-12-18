import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui/web/deepseek_signin_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

const _nativeChannel = MethodChannel('dev.grassbag/native');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, null);
    debugDefaultTargetPlatformOverride = null;
    GrassBagController.allowLoopbackRemoteForTest = false;
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('Post-sign-in lightweight refresh & fast account polling (no 19-way storm)', () {
    setUp(() {
      final prev = HttpOverrides.current;
      HttpOverrides.global = LoopbackHttpOverrides();
      addTearDown(() => HttpOverrides.global = prev);
    });

    test(
      'sign-in transition via refreshAccount(fast: true) calls ONLY /models immediately (zero 19-way hydration storm) and defers full /account fetch',
      () async {
        GrassBagController.allowLoopbackRemoteForTest = true;

        var signedIn = false;
        var recording = false;
        final postSignInRequests = <String>[];
        final accountFastQueries = <String>[];

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((req) async {
          final path = req.uri.path;
          final query = req.uri.query;
          final fullPath = query.isEmpty ? path : '$path?$query';
          if (recording) {
            postSignInRequests.add(fullPath);
          }

          if (path == '/gbridge/v1/stream' && WebSocketTransformer.isUpgradeRequest(req)) {
            final ws = await WebSocketTransformer.upgrade(req);
            ws.add(jsonEncode({
              'op': 'welcome',
              'bootId': 'boot-ios-signin-test-1',
              'currentSeq': 1,
              'resumed': false,
              'heartbeatMs': 20000,
              'pendingInteractions': const [],
            }));
            ws.listen((_) {}, onDone: () {});
            return;
          }

          void replyJson(Map<String, dynamic> data, {int status = 200}) {
            req.response
              ..statusCode = status
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(data));
            unawaited(req.response.close());
          }

          if (path == '/gbridge/v1/meta/ping' || path == '/gbridge/v1/ping') {
            replyJson({'v': 1, 'ok': true, 'bridgeVersion': '1.9.0'});
            return;
          }
          if (path == '/gbridge/v1/capabilities') {
            replyJson({
              'v': 1,
              'bridgeVersion': '1.9.0',
              'dshVersion': '0.9.5',
              'bootId': 'boot-ios-signin-test-1',
              'bridgeMode': 'lan',
              'host': {
                'name': 'IosLocal',
                'platform': 'darwin',
                'arch': 'arm64',
                'isLocalAndroid': false,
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
              },
              'endpointsCount': 60,
            });
            return;
          }
          if (path == '/gbridge/v1/bootstrap') {
            replyJson({
              'v': 1,
              'sessionsOk': true,
              'workspacesOk': true,
              'modelsOk': true,
              'sessions': const [],
              'workspaces': const [],
              'models': {
                'v': 1,
                'catalog': {
                  'routableProviders': ['openai'],
                  'groups': [
                    {
                      'id': 'openai',
                      'name': 'OpenAI',
                      'models': [
                        {'id': 'gpt-4o', 'name': 'GPT-4o'},
                      ],
                    },
                  ],
                },
              },
              'account': {
                'v': 1,
                'fast': true,
                'state': {'status': 'signed-out'},
                'profile': null,
                'balance': null,
              },
            });
            return;
          }
          if (path == '/gbridge/v1/settings/manifest') {
            replyJson({
              'v': 1,
              'sections': [
                {'id': 'general', 'title': '通用', 'order': 1},
              ],
            });
            return;
          }
          if (path == '/gbridge/v1/account') {
            final isFast = req.uri.queryParameters['fast'] == '1' ||
                req.uri.queryParameters['fast'] == 'true';
            accountFastQueries.add(isFast ? 'fast' : 'full');
            if (!signedIn) {
              replyJson({
                'v': 1,
                'fast': isFast,
                'state': {'status': 'signed-out'},
                'profile': null,
                'balance': null,
              });
              return;
            }
            if (isFast) {
              replyJson({
                'v': 1,
                'fast': true,
                'state': {'status': 'signed-in'},
                'profile': null,
                'balance': null,
              });
            } else {
              replyJson({
                'v': 1,
                'fast': false,
                'state': {'status': 'signed-in'},
                'profile': {'name': 'DeepSeek iOS User'},
                'balance': {'currency': 'CNY', 'total': 42.5},
              });
            }
            return;
          }
          if (path == '/gbridge/v1/models') {
            replyJson({
              'v': 1,
              'catalog': {
                'routableProviders': ['deepseek'],
                'default': {'provider': 'deepseek', 'model': 'deepseek-chat'},
                'groups': [
                  {
                    'id': 'deepseek',
                    'name': 'DeepSeek',
                    'models': [
                      {'id': 'deepseek-chat', 'name': 'DeepSeek Chat'},
                    ],
                  },
                ],
              },
            });
            return;
          }
          replyJson({'v': 1});
        });

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        final host = ctrl.addRemoteHost(
          'http://127.0.0.1:${server.port}',
          name: 'iOS Loopback Mock',
          token: 'test-token',
          autoProbe: false,
          silent: true,
        );
        expect(host, isNotNull);
        await ctrl.switchHost(host!.id, awaitConnect: true);

        // Wait for initial connect + Stage 2 hydration to settle completely before recording.
        final settleDeadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(settleDeadline)) {
          final st = container.read(appProvider);
          if (st.isDshConnected && !st.hydratingDomains) break;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));

        // Simulate signing in state while page polls with fast: true.
        // ignore: invalid_use_of_protected_member
        ctrl.state = ctrl.state.copyWith(accountSigningIn: true);
        signedIn = true;
        accountFastQueries.clear();
        postSignInRequests.clear();
        recording = true;

        await ctrl.refreshAccount(silent: true, fast: true);
        // Let the immediate post-sign-in `_refreshModelsOnly` complete, staying well before 1200ms.
        await Future<void>.delayed(const Duration(milliseconds: 250));

        expect(container.read(appProvider).isAccountSignedIn, isTrue);
        expect(container.read(appProvider).accountSigningIn, isFalse);
        expect(container.read(appProvider).hasAvailableModels, isTrue);
        expect(accountFastQueries, ['fast']);
        expect(
          postSignInRequests,
          contains('/gbridge/v1/models'),
          reason: 'Sign-in must immediately sync /models via _refreshModelsOnly',
        );
        // Must NEVER trigger the 19-endpoint full domain hydration storm on sign-in!
        const forbiddenStormEndpoints = <String>[
          '/gbridge/v1/settings',
          '/gbridge/v1/credentials',
          '/gbridge/v1/sessions',
          '/gbridge/v1/workspaces',
          '/gbridge/v1/presets',
          '/gbridge/v1/permissions',
          '/gbridge/v1/plugins',
          '/gbridge/v1/skills',
          '/gbridge/v1/mcp',
          '/gbridge/v1/schedules',
        ];
        for (final ep in forbiddenStormEndpoints) {
          expect(
            postSignInRequests.any((r) => r.startsWith(ep)),
            isFalse,
            reason: 'Post-sign-in sync must NOT hit $ep (saw: $postSignInRequests)',
          );
        }

        // Verify refreshModelCatalog() itself is also lightweight by default.
        postSignInRequests.clear();
        await ctrl.refreshModelCatalog();
        expect(postSignInRequests, ['/gbridge/v1/models']);

        // Wait past the 1200ms settle window: deferred full /account hydrates profile cleanly,
        // still with ZERO 19-endpoint hydration storm!
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        expect(container.read(appProvider).accountDisplayName, 'DeepSeek iOS User');
        expect(accountFastQueries, ['fast', 'full']);
        for (final ep in forbiddenStormEndpoints) {
          expect(
            postSignInRequests.any((r) => r.startsWith(ep)),
            isFalse,
            reason: 'Deferred post-sign-in refresh must NOT trigger 19-way storm ($ep)',
          );
        }
      },
    );
  });

  group('upgradeLocalDsh real version verification', () {
    test('normalizeDshVersionTag and didLocalDshUpgradeReachTarget normalize leading v and reject stale/empty versions', () {
      expect(normalizeDshVersionTag('v1.2.3'), '1.2.3');
      expect(normalizeDshVersionTag('V2.0.0-beta.1'), '2.0.0-beta.1');
      expect(normalizeDshVersionTag('  1.4.0  '), '1.4.0');
      expect(normalizeDshVersionTag('unknown'), '');
      expect(normalizeDshVersionTag('desktop'), '');
      expect(normalizeDshVersionTag(''), '');
      expect(normalizeDshVersionTag(null), '');

      expect(
        didLocalDshUpgradeReachTarget(targetVersion: 'v1.2.0', actualVersion: '1.2.0'),
        isTrue,
      );
      expect(
        didLocalDshUpgradeReachTarget(targetVersion: '1.2.0', actualVersion: 'V1.2.0'),
        isTrue,
      );
      expect(
        didLocalDshUpgradeReachTarget(targetVersion: '1.2.0', actualVersion: '1.0.0'),
        isFalse,
      );
      expect(
        didLocalDshUpgradeReachTarget(targetVersion: '1.2.0', actualVersion: ''),
        isFalse,
      );
      expect(
        didLocalDshUpgradeReachTarget(targetVersion: '1.2.0', actualVersion: 'unknown'),
        isFalse,
      );
      expect(
        didLocalDshUpgradeReachTarget(targetVersion: '', actualVersion: '1.2.0'),
        isTrue,
      );
      expect(
        didLocalDshUpgradeReachTarget(targetVersion: '', actualVersion: ''),
        isFalse,
      );
    });

    test('rejects fake upgrade when native runtime stays on old version (preserves dshLatest & shows error)', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      var reportedVersion = '1.0.0';
      var upgradeAbSlotCalls = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_nativeChannel, (call) async {
        switch (call.method) {
          case 'runtime.upgradeAb':
            upgradeAbSlotCalls++;
            // Simulate a buggy native bridge claiming ok=true without actually upgrading.
            return <String, Object?>{'ok': true};
          case 'runtime.status':
            return <String, Object?>{
              'initialized': true,
              'containerExtracted': true,
              'engineRunning': true,
              'engineState': 'running',
              'dshVersion': reportedVersion,
              'bridgeVersion': '1.9.0',
              'bridgeHttpUrl': 'http://127.0.0.1:13080',
              'bridgeToken': '',
            };
          case 'permissions.status':
            return <String, Object?>{};
          case 'device.powerThermalStatus':
            return <String, Object?>{'thermalStatus': 0, 'powerSaveMode': false};
          default:
            return null;
        }
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      // Seed local host with an available update 1.0.0 -> 1.2.0.
      // ignore: invalid_use_of_protected_member
      ctrl.state = ctrl.state.copyWith(
        hosts: [
          for (final h in ctrl.state.hosts)
            h.isLocal
                ? h.copyWith(
                    dshVersion: '1.0.0',
                    dshLatest: '1.2.0',
                    updatingDsh: false,
                  )
                : h,
        ],
      );

      await ctrl.upgradeLocalDsh();

      expect(upgradeAbSlotCalls, 1);
      final afterFake = container.read(appProvider);
      expect(afterFake.localHost.updatingDsh, isFalse);
      expect(afterFake.localHost.dshVersion, '1.0.0');
      expect(
        afterFake.localHost.dshLatest,
        '1.2.0',
        reason: 'Must NOT overwrite dshLatest with old version when upgrade did not take effect',
      );
      expect(afterFake.toast, isNotNull);
      expect(afterFake.toast!.tone, isNot(ToastTone.ok));
      expect(afterFake.toast!.text, contains('未生效'));
      expect(afterFake.toast!.detail ?? afterFake.toast!.text, contains('1.0.0'));

      // Now simulate a genuine upgrade landing on v1.2.0 (with leading v prefix).
      reportedVersion = 'v1.2.0';
      await ctrl.upgradeLocalDsh();

      expect(upgradeAbSlotCalls, 2);
      final afterReal = container.read(appProvider);
      expect(afterReal.localHost.updatingDsh, isFalse);
      expect(afterReal.localHost.dshVersion, '1.2.0');
      expect(afterReal.localHost.dshLatest, '1.2.0');
      expect(afterReal.localHost.dshPrevVersion, '1.0.0');
      expect(afterReal.toast?.tone, ToastTone.ok);
      expect(afterReal.toast?.text, contains('v1.2.0'));
    });
  });

  group('iOS vs Android thermal relief scale mapping', () {
    test('prefers explicit native thermalReliefLevel when present', () {
      expect(
        resolveThermalReliefLevel(
          {'thermalReliefLevel': 3, 'thermalStatus': 0, 'powerSaveMode': false},
          isAppleThermalScale: true,
        ),
        3,
      );
      expect(
        resolveThermalReliefLevel(
          {'thermalReliefLevel': 9, 'thermalStatus': 0},
          isAppleThermalScale: false,
        ),
        3,
      );
      expect(
        resolveThermalReliefLevel(
          {'thermalReliefLevel': -2, 'thermalStatus': 3},
          isAppleThermalScale: true,
        ),
        0,
      );
    });

    test('maps Apple ProcessInfo.ThermalState 0/1/2/3 accurately to L0/L1/L2/L3', () {
      // .nominal -> L0
      expect(
        resolveThermalReliefLevel(
          {'thermalStatus': 0, 'powerSaveMode': false, 'shouldThrottleGlass': false},
          isAppleThermalScale: true,
        ),
        0,
      );
      // .nominal + Low Power Mode -> L1 (does NOT over-escalate to L2 despite shouldThrottleGlass)
      expect(
        resolveThermalReliefLevel(
          {'thermalStatus': 0, 'powerSaveMode': true, 'shouldThrottleGlass': true},
          isAppleThermalScale: true,
        ),
        1,
      );
      // .fair -> L1 (previously dropped to L0 on Android scale!)
      expect(
        resolveThermalReliefLevel(
          {'thermalStatus': 1, 'powerSaveMode': false, 'shouldThrottleGlass': false},
          isAppleThermalScale: true,
        ),
        1,
      );
      // .serious -> L2
      expect(
        resolveThermalReliefLevel(
          {'thermalStatus': 2, 'powerSaveMode': false, 'shouldThrottleGlass': true},
          isAppleThermalScale: true,
        ),
        2,
      );
      // .critical -> L3 (previously capped at L2 on Android scale!)
      expect(
        resolveThermalReliefLevel(
          {'thermalStatus': 3, 'powerSaveMode': false, 'shouldThrottleGlass': true},
          isAppleThermalScale: true,
        ),
        3,
      );
      // Explicit event platform flag ('ios') also selects Apple 0..3 scale
      expect(
        resolveThermalReliefLevel(
          {'platform': 'ios', 'thermalStatus': 3, 'powerSaveMode': false},
          isAppleThermalScale: false,
        ),
        3,
      );
    });

    test('preserves Android PowerManager 0..6 mapping with zero regression', () {
      // NONE (0) & LIGHT (1) -> L0
      expect(
        resolveThermalReliefLevel({'thermalStatus': 0, 'powerSaveMode': false}, isAppleThermalScale: false),
        0,
      );
      expect(
        resolveThermalReliefLevel({'thermalStatus': 1, 'powerSaveMode': false}, isAppleThermalScale: false),
        0,
      );
      // Power save or MODERATE (2) -> L1
      expect(
        resolveThermalReliefLevel({'thermalStatus': 0, 'powerSaveMode': true}, isAppleThermalScale: false),
        1,
      );
      expect(
        resolveThermalReliefLevel({'thermalStatus': 2, 'powerSaveMode': false}, isAppleThermalScale: false),
        1,
      );
      // SEVERE (3) or shouldThrottleGlass -> L2
      expect(
        resolveThermalReliefLevel({'thermalStatus': 3, 'powerSaveMode': false}, isAppleThermalScale: false),
        2,
      );
      expect(
        resolveThermalReliefLevel({'thermalStatus': 1, 'shouldThrottleGlass': true}, isAppleThermalScale: false),
        2,
      );
      // CRITICAL (4), EMERGENCY (5), SHUTDOWN (6) -> L3
      for (final status in const [4, 5, 6]) {
        expect(
          resolveThermalReliefLevel({'thermalStatus': status, 'powerSaveMode': false}, isAppleThermalScale: false),
          3,
        );
      }
    });
  });

  group('engine_state redundant runtime.status refresh guard', () {
    const runningStatus = NativeRuntimeStatus(
      initialized: true,
      engineRunning: true,
      engineState: 'running',
    );
    const startingStatus = NativeRuntimeStatus(
      initialized: true,
      engineRunning: false,
      engineState: 'starting',
    );

    test('suppresses redundant iOS refresh immediately after matching runtime.state push', () {
      final now = DateTime(2026, 12, 19, 3, 0, 1);
      final pushedAt = now.subtract(const Duration(milliseconds: 50));

      expect(
        shouldRefreshNativeStatusForEngineStateEvent(
          eventData: const {'engineState': 'running', 'engineRunning': true},
          currentStatus: runningStatus,
          nativeStatusHydrated: true,
          isAppleNative: true,
          now: now,
          lastRuntimeStatePushAt: pushedAt,
        ),
        isFalse,
      );
    });

    test('still refreshes when state actually changed or cooldown elapsed', () {
      final now = DateTime(2026, 12, 19, 3, 0, 5);
      final recentPush = now.subtract(const Duration(milliseconds: 50));
      final stalePush = now.subtract(const Duration(milliseconds: 2500));

      // State transition on iOS -> must refresh
      expect(
        shouldRefreshNativeStatusForEngineStateEvent(
          eventData: const {'engineState': 'stopped', 'engineRunning': false},
          currentStatus: runningStatus,
          nativeStatusHydrated: true,
          isAppleNative: true,
          now: now,
          lastRuntimeStatePushAt: recentPush,
        ),
        isTrue,
      );

      // Cooldown expired -> must refresh
      expect(
        shouldRefreshNativeStatusForEngineStateEvent(
          eventData: const {'engineState': 'running', 'engineRunning': true},
          currentStatus: runningStatus,
          nativeStatusHydrated: true,
          isAppleNative: true,
          now: now,
          lastRuntimeStatePushAt: stalePush,
        ),
        isTrue,
      );

      // Android state transition -> must refresh
      expect(
        shouldRefreshNativeStatusForEngineStateEvent(
          eventData: const {'state': 'error', 'error': 'boom'},
          currentStatus: startingStatus,
          nativeStatusHydrated: true,
          isAppleNative: false,
          now: now,
          lastNativeStatusRefreshAt: recentPush,
        ),
        isTrue,
      );

      // Duplicate identical Android event within 800ms cooldown -> suppressed
      expect(
        shouldRefreshNativeStatusForEngineStateEvent(
          eventData: const {'state': 'starting'},
          currentStatus: startingStatus,
          nativeStatusHydrated: true,
          isAppleNative: false,
          now: now,
          lastNativeStatusRefreshAt: recentPush,
        ),
        isFalse,
      );
    });
  });

  group('DeepSeekSignInPage polling overlap & teardown safety', () {
    test('DeepSeekPollGate blocks overlapping polls until the in-flight poll completes', () async {
      final gate = DeepSeekPollGate();
      final firstDone = Completer<void>();
      var runs = 0;

      final first = gate.runIfIdle(() async {
        runs++;
        await firstDone.future;
      });
      expect(gate.isInFlight, isTrue);

      final overlapping = await gate.runIfIdle(() async {
        runs++;
      });
      expect(overlapping, isFalse);
      expect(runs, 1);

      firstDone.complete();
      expect(await first, isTrue);
      expect(gate.isInFlight, isFalse);

      final next = await gate.runIfIdle(() async {
        runs++;
      });
      expect(next, isTrue);
      expect(runs, 2);
    });

    test('deepseek_signin_page removes dispose about:blank navigation and uses fast poll + post-frame maybePop', () {
      final src = File('lib/ui/web/deepseek_signin_page.dart').readAsStringSync();
      expect(
        src.contains("loadRequest(Uri.parse('about:blank'))"),
        isFalse,
        reason: 'dispose() must NOT inject about:blank navigation into a tearing-down WKWebView',
      );
      expect(src.contains('refreshAccount(silent: true, fast: true)'), isTrue);
      expect(src.contains('_popScheduled'), isTrue);
      expect(src.contains('addPostFrameCallback'), isTrue);
      expect(src.contains('maybePop()'), isTrue);
    });
  });
}
