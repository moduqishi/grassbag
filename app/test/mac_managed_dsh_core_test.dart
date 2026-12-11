import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel('dev.grassbag/native');

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, null);
  });

  group('macOS Zero-Config Managed DSH Core (Desktop & CLI)', () {
    test('auto-starts GrassBag-managed Desktop core when external DSH Desktop has unsynced token', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

      var managedRunning = false;
      var startEngineCalls = 0;
      var configuredMode = 'auto';

      Map<String, Object?> catalogPayload() => <String, Object?>{
            'configuredMode': configuredMode,
            'activeCore': managedRunning ? 'desktop' : '',
            'activeProfile': managedRunning ? 'desktop' : '',
            'engineState': managedRunning ? 'running' : 'stopped',
            'anyHealthy': true,
            'canInstallCli': true,
            'installingCli': false,
            'desktop': <String, Object?>{
              'installed': true,
              'healthy': true,
              'version': '0.2.2-rc.5',
              'profileReady': true,
              'error': '',
            },
            'cli': <String, Object?>{
              'installed': true,
              'healthy': false,
              'version': '0.1.7-rc.2',
              'binPath': '/opt/homebrew/bin/dsh',
              'error': 'CLI 文件不完整',
            },
          };

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
        switch (call.method) {
          case 'mac.hostInfo':
            return <String, Object?>{
              'hostEnv': 'macOS 15.4 (Apple Silicon) · Node 24.22.3',
              'dshAppVersion': '0.2.2-rc.5',
              'dshInstalled': true,
            };
          case 'mac.discoverLocalDsh':
            if (managedRunning) {
              return <String, Object?>{
                'found': true,
                'managedByGrassBag': true,
                'address': 'http://127.0.0.1:55901',
                'port': 55901,
                'name': '本机 DSH Desktop 核心',
                'hasGbridge': true,
                'requiresAuth': false,
                'tokenValid': true,
                'token': 'gb-managed-secret-token',
                'surface': 'webServer',
                'bridgeVersion': '0.2.2',
                'dshVersion': '0.2.2-rc.5',
                'configuredMode': configuredMode,
                'hostEnv': 'macOS 15.4 (Apple Silicon) · Node 24.22.3',
                'catalog': catalogPayload(),
              };
            }
            // Reproduce user's exact screenshot state: external DSH Desktop running on :3081 with unsynced token!
            return <String, Object?>{
              'found': true,
              'managedByGrassBag': false,
              'address': 'http://127.0.0.1:3081',
              'port': 3081,
              'name': '本机 DSH Desktop',
              'hasGbridge': true,
              'requiresAuth': true,
              'tokenValid': false,
              'cookieValid': false,
              'tokenFilePresent': true,
              'surface': 'lan-bridge',
              'dshVersion': '0.2.2-rc.5',
              'configuredMode': configuredMode,
              'hostEnv': 'macOS 15.4 (Apple Silicon) · Node 24.22.3',
              'catalog': catalogPayload(),
            };
          case 'runtime.startEngine':
            startEngineCalls++;
            managedRunning = true;
            return <String, Object?>{
              'ok': true,
              'address': 'http://127.0.0.1:55901',
              'token': 'gb-managed-secret-token',
              'activeCore': 'desktop',
              'activeProfile': 'desktop',
              'dshVersion': '0.2.2-rc.5',
              'bridgeVersion': '0.2.2',
            };
          case 'mac.engineCatalog':
            return catalogPayload();
          case 'runtime.status':
            return <String, Object?>{
              'initialized': true,
              'engineState': managedRunning ? 'running' : 'stopped',
              'engineRunning': managedRunning,
              'dshVersion': '0.2.2-rc.5',
              'bridgeVersion': '0.2.2',
              'containerVersion': 'macOS 15.4 (Apple Silicon) · Node 24.22.3',
              'executorMode': managedRunning ? 'desktop' : 'auto',
              'configuredExecutorMode': configuredMode,
              'bridgeHttpUrl': managedRunning ? 'http://127.0.0.1:55901' : '',
              'bridgeToken': managedRunning ? 'gb-managed-secret-token' : '',
              'bridgeReady': managedRunning,
            };
          case 'runtime.engineLogs':
            return <String>['[grassbag] 核心已就绪：http://127.0.0.1:55901'];
          default:
            return null;
        }
      });

      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);

      await ctrl.probeAndRefreshHost('local');

      // GrassBag must NOT get stuck on needs_auth; it must auto-boot its own zero-config managed core!
      expect(startEngineCalls, equals(1));
      expect(ctrl.state.localHost.address, equals('http://127.0.0.1:55901'));
      expect(ctrl.state.localHost.bridgeMode, equals('managed'));
      expect(ctrl.state.localHost.name, equals('本机 DSH Desktop 核心'));
      expect(ctrl.state.localHost.dshVersion, equals('0.2.2-rc.5'));
      expect(ctrl.state.localHost.lastErrorCode, isNot('needs_auth'));
      expect(ctrl.state.macDshCatalog['activeCore'], equals('desktop'));
      expect(ctrl.state.engineLogs, contains('[grassbag] 核心已就绪：http://127.0.0.1:55901'));
    });

    test('supports switching to CLI core, stopping, restarting, and one-click CLI install on macOS', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

      var configuredMode = 'auto';
      var managedRunning = false;
      var cliHealthy = false;
      var stopCalls = 0;
      var restartCalls = 0;
      var installCliCalls = 0;
      String? lastSetExecutor;

      Map<String, Object?> catalogPayload() => <String, Object?>{
            'configuredMode': configuredMode,
            'activeCore': managedRunning ? 'cli' : '',
            'activeProfile': managedRunning ? 'web' : '',
            'engineState': managedRunning ? 'running' : 'stopped',
            'anyHealthy': cliHealthy,
            'canInstallCli': true,
            'installingCli': false,
            'desktop': <String, Object?>{
              'installed': false,
              'healthy': false,
              'version': '',
              'profileReady': false,
              'error': '',
            },
            'cli': <String, Object?>{
              'installed': cliHealthy,
              'healthy': cliHealthy,
              'version': cliHealthy ? '0.2.2-rc.5' : '',
              'binPath': cliHealthy ? '/opt/homebrew/bin/dsh' : '',
              'error': '',
            },
          };

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
        switch (call.method) {
          case 'mac.installCliCore':
            installCliCalls++;
            cliHealthy = true;
            return <String, Object?>{
              'ok': true,
              'version': '0.2.2-rc.5',
              'binPath': '/opt/homebrew/bin/dsh',
            };
          case 'runtime.setExecutor':
            lastSetExecutor = (call.arguments as Map?)?['mode']?.toString();
            configuredMode = lastSetExecutor ?? 'auto';
            if (configuredMode == 'cli' && cliHealthy) {
              managedRunning = true;
            }
            return <String, Object?>{
              'ok': true,
              'mode': configuredMode,
              'status': <String, Object?>{
                'initialized': cliHealthy,
                'engineState': managedRunning ? 'running' : 'stopped',
                'engineRunning': managedRunning,
                'dshVersion': '0.2.2-rc.5',
                'executorMode': managedRunning ? 'cli' : configuredMode,
                'configuredExecutorMode': configuredMode,
              },
            };
          case 'runtime.startEngine':
            managedRunning = cliHealthy;
            return <String, Object?>{
              'ok': cliHealthy,
              'address': 'http://127.0.0.1:55912',
              'token': 'gb-cli-secret-token',
              'activeCore': 'cli',
              'activeProfile': 'web',
              'dshVersion': '0.2.2-rc.5',
              'bridgeVersion': '0.2.2',
            };
          case 'runtime.restartEngine':
            restartCalls++;
            managedRunning = cliHealthy;
            return <String, Object?>{
              'ok': cliHealthy,
              'address': 'http://127.0.0.1:55913',
              'token': 'gb-cli-secret-token-2',
              'activeCore': 'cli',
              'dshVersion': '0.2.2-rc.5',
            };
          case 'runtime.stopEngine':
            stopCalls++;
            managedRunning = false;
            return <String, Object?>{'ok': true};
          case 'mac.discoverLocalDsh':
            return <String, Object?>{
              'found': managedRunning,
              'managedByGrassBag': managedRunning,
              'address': 'http://127.0.0.1:55912',
              'name': '本机 DSH 命令行核心',
              'hasGbridge': true,
              'requiresAuth': false,
              'tokenValid': managedRunning,
              'token': managedRunning ? 'gb-cli-secret-token' : '',
              'dshVersion': cliHealthy ? '0.2.2-rc.5' : '',
              'configuredMode': configuredMode,
              'hostEnv': 'macOS 15.4 (Apple Silicon) · Node 24.22.3',
              'catalog': catalogPayload(),
            };
          case 'mac.engineCatalog':
            return catalogPayload();
          case 'runtime.status':
            return <String, Object?>{
              'initialized': cliHealthy,
              'engineState': managedRunning ? 'running' : 'stopped',
              'engineRunning': managedRunning,
              'dshVersion': cliHealthy ? '0.2.2-rc.5' : '未安装',
              'executorMode': managedRunning ? 'cli' : configuredMode,
              'configuredExecutorMode': configuredMode,
            };
          case 'runtime.engineLogs':
            return <String>['[grassbag] CLI core ready'];
          default:
            return null;
        }
      });

      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);

      // 1. One-click CLI install automatically installs AND boots CLI core
      await ctrl.installMacDshCliCore();
      expect(installCliCalls, equals(1));
      expect(managedRunning, isTrue);
      expect(ctrl.state.localHost.name, equals('本机 DSH 命令行核心'));
      expect(ctrl.state.localHost.bridgeMode, equals('managed'));

      // 2. Explicit mode switch to CLI
      await ctrl.setMacDshEngineMode('cli');
      expect(lastSetExecutor, equals('cli'));

      // 3. Stop managed core
      await ctrl.stopLocalEngine();
      expect(stopCalls, equals(1));
      expect(managedRunning, isFalse);

      // 4. Restart managed core brings it back online
      await ctrl.restartLocalEngine();
      expect(restartCalls, equals(1));
      expect(managedRunning, isTrue);
    });
  });
}
