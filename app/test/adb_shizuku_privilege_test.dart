import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/settings/permissions_center_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel('dev.grassbag/native');

  group('Pre-installed Container ADB Toolkit & Privilege Models', () {
    test('kDefaultContainerToolkits includes pre-installed android-adb toolkit', () {
      final adbTk = kDefaultContainerToolkits.firstWhere((t) => t.id == 'android-adb');
      expect(adbTk.installed, isTrue);
      expect(adbTk.packages, contains('adb'));
      expect(adbTk.sizeLabel, contains('已预装'));
    });

    test('NativeAdbPrivilegeStatus parses Shizuku & Wireless ADB channels cleanly', () {
      final shizukuSnap = NativeAdbPrivilegeStatus.fromMap(const {
        'sdkInt': 35,
        'shizukuInstalled': true,
        'shizukuRunning': true,
        'shizukuAuthorized': true,
        'shizukuUid': 2000,
        'shizukuPrivilegeMode': 'shell',
        'activeChannel': 'shizuku',
        'privilegeReady': true,
      });
      expect(shizukuSnap.privilegeReady, isTrue);
      expect(shizukuSnap.activeChannelShortLabel, 'Shizuku');
      expect(shizukuSnap.activeChannelDetailLabel, 'Shizuku (ADB Shell)');

      final wirelessSnap = NativeAdbPrivilegeStatus.fromMap(const {
        'sdkInt': 35,
        'containerExtracted': true,
        'containerAdbReady': true,
        'hasSavedKeypair': true,
        'adbConnected': true,
        'connectedAdbSerial': '127.0.0.1:41288',
        'activeChannel': 'wireless_adb',
        'privilegeReady': true,
      });
      expect(wirelessSnap.privilegeReady, isTrue);
      expect(wirelessSnap.activeChannelShortLabel, '本机无线 ADB');
      expect(wirelessSnap.activeChannelDetailLabel, '无线 ADB (127.0.0.1:41288)');

      final unhealthySdk37Snap = NativeAdbPrivilegeStatus.fromMap(const {
        'sdkInt': 37,
        'shizukuInstalled': true,
        'shizukuRunning': true,
        'shizukuAuthorized': true,
        'shizukuHealthy': false,
        'shizukuShellHealthy': false,
        'adbConnected': false,
        'privilegeReady': false,
        'activeChannel': 'none',
        'lastError': 'Shizuku 服务进程无响应',
      });
      expect(unhealthySdk37Snap.shizukuUnhealthy, isTrue);
      expect(unhealthySdk37Snap.privilegeReady, isFalse);
      expect(unhealthySdk37Snap.sdk37ShizukuAppListBug, isTrue);
      expect(unhealthySdk37Snap.activeChannelDetailLabel, 'Shizuku (服务无响应)');
    });
  });

  group('Shizuku Authorization, Wireless ADB Direct Pairing & 1-Tap Grant All UI', () {
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, null);
    });

    testWidgets(
      'Shizuku 1-tap authorization unlocks 1-tap grant all permissions from 1/6 to 6/6',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;

        var shizukuAuthorized = false;
        var allPermsGranted = false;
        var requestShizukuCalls = 0;
        var grantAllCalls = 0;

        Map<String, Object?> buildPermsMap() => {
              'accessibilityEnabled': allPermsGranted,
              'accessibilitySettingEnabled': allPermsGranted,
              'accessibilitySystemBound': allPermsGranted,
              'overlayGranted': allPermsGranted,
              'allFilesGranted': allPermsGranted,
              'batteryOptIgnored': allPermsGranted,
              'backgroundRestricted': false,
              'engineServiceActive': true,
              'notificationsGranted': true,
              'microphoneGranted': allPermsGranted,
              'shizukuInstalled': true,
              'shizukuRunning': true,
              'shizukuAuthorized': shizukuAuthorized,
              'shizukuUid': shizukuAuthorized ? 2000 : -1,
              'adbPrivilegeReady': shizukuAuthorized,
              'activePrivilegeChannel': shizukuAuthorized ? 'shizuku' : 'none',
              'sdkInt': 35,
            };

        Map<String, Object?> buildAdbMap() => {
              'sdkInt': 35,
              'wirelessPairingSupported': true,
              'developerOptionsEnabled': true,
              'containerExtracted': true,
              'containerAdbReady': true,
              'hasSavedKeypair': false,
              'shizukuInstalled': true,
              'shizukuRunning': true,
              'shizukuAuthorized': shizukuAuthorized,
              'shizukuUid': shizukuAuthorized ? 2000 : -1,
              'shizukuPrivilegeMode': shizukuAuthorized ? 'shell' : '',
              'pairingModeActive': false,
              'pairingBusy': false,
              'grantAllBusy': false,
              'discoveredPairingPort': 0,
              'discoveredConnectPort': 0,
              'adbConnected': false,
              'connectedAdbSerial': '',
              'privilegeReady': shizukuAuthorized,
              'activeChannel': shizukuAuthorized ? 'shizuku' : 'none',
              'lastMessage': '',
            };

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, (call) async {
          switch (call.method) {
            case 'permissions.status':
              return buildPermsMap();
            case 'safety.status':
              return <String, Object?>{'policy': 'ask', 'audit': const <Object?>[]};
            case 'adb.status':
              return buildAdbMap();
            case 'adb.requestShizuku':
              requestShizukuCalls++;
              shizukuAuthorized = true;
              return <String, Object?>{
                'ok': true,
                'authorized': true,
                'status': buildAdbMap(),
              };
            case 'permissions.grantAllViaAdb':
              grantAllCalls++;
              allPermsGranted = true;
              return <String, Object?>{
                'ok': true,
                'channel': 'shizuku',
                'channelLabel': 'Shizuku',
                'permissions': buildPermsMap(),
                'status': buildAdbMap(),
              };
            default:
              return null;
          }
        });

        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
              home: const Scaffold(
                body: SingleChildScrollView(child: PermissionsCenterView()),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('已开启 1 / 6 项系统权限'), findsOneWidget);
        expect(find.text('Shizuku 快捷授权'), findsOneWidget);
        expect(find.text('一键授权'), findsOneWidget);

        // Tap Shizuku tile to authorize via Shizuku
        await tester.tap(find.byKey(const ValueKey('tile-shizuku-auth')));
        await tester.pumpAndSettle();

        expect(requestShizukuCalls, 1);
        expect(container.read(appProvider).adbPrivilege.shizukuAuthorized, isTrue);
        expect(find.byKey(const ValueKey('perm-cta-adb-grant-all')), findsOneWidget);

        // Tap Hero 1-Tap Grant All Permissions button
        await tester.tap(find.byKey(const ValueKey('perm-cta-adb-grant-all')));
        await tester.pumpAndSettle();

        expect(grantAllCalls, 1);
        expect(find.text('已开启 6 / 6 项系统权限'), findsOneWidget);
        expect(find.text('核心就绪'), findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
        debugDefaultTargetPlatformOverride = null;
      },
    );

    testWidgets(
      'Direct Wireless ADB pairing sheet discovers mDNS port, pairs with 6-digit code, and grants all permissions',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;

        var pairingActive = false;
        var adbConnected = false;
        var allGranted = false;
        String? lastPairedCode;
        int? lastPairedPort;

        Map<String, Object?> buildPermsMap() => {
              'accessibilityEnabled': allGranted,
              'accessibilitySettingEnabled': allGranted,
              'accessibilitySystemBound': allGranted,
              'overlayGranted': allGranted,
              'allFilesGranted': allGranted,
              'batteryOptIgnored': allGranted,
              'backgroundRestricted': false,
              'engineServiceActive': true,
              'notificationsGranted': true,
              'microphoneGranted': allGranted,
              'shizukuInstalled': false,
              'shizukuRunning': false,
              'shizukuAuthorized': false,
              'adbPrivilegeReady': adbConnected,
              'activePrivilegeChannel': adbConnected ? 'wireless_adb' : 'none',
              'sdkInt': 35,
            };

        Map<String, Object?> buildAdbMap() => {
              'sdkInt': 35,
              'wirelessPairingSupported': true,
              'developerOptionsEnabled': true,
              'containerExtracted': true,
              'containerAdbReady': true,
              'hasSavedKeypair': adbConnected,
              'shizukuInstalled': false,
              'shizukuRunning': false,
              'shizukuAuthorized': false,
              'pairingModeActive': pairingActive,
              'pairingBusy': false,
              'grantAllBusy': false,
              'discoveredPairingHost': '127.0.0.1',
              'discoveredPairingPort': pairingActive ? 39123 : 0,
              'discoveredConnectHost': '127.0.0.1',
              'discoveredConnectPort': 41555,
              'adbConnected': adbConnected,
              'connectedAdbSerial': adbConnected ? '127.0.0.1:41555' : '',
              'privilegeReady': adbConnected,
              'activeChannel': adbConnected ? 'wireless_adb' : 'none',
              'lastMessage': '',
            };

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, (call) async {
          switch (call.method) {
            case 'permissions.status':
              return buildPermsMap();
            case 'safety.status':
              return <String, Object?>{'policy': 'ask', 'audit': const <Object?>[]};
            case 'adb.status':
              return buildAdbMap();
            case 'adb.startWirelessPairing':
              pairingActive = true;
              return <String, Object?>{'ok': true, 'status': buildAdbMap()};
            case 'adb.pairWireless':
              final args = (call.arguments as Map?) ?? const {};
              lastPairedCode = args['code']?.toString();
              lastPairedPort = (args['port'] as num?)?.toInt() ?? 39123;
              pairingActive = false;
              adbConnected = true;
              return <String, Object?>{
                'ok': true,
                'paired': true,
                'connected': true,
                'serial': '127.0.0.1:41555',
                'status': buildAdbMap(),
              };
            case 'permissions.grantAllViaAdb':
              allGranted = true;
              return <String, Object?>{
                'ok': true,
                'channel': 'wireless_adb',
                'channelLabel': '本机无线 ADB',
                'permissions': buildPermsMap(),
                'status': buildAdbMap(),
              };
            default:
              return null;
          }
        });

        final container = ProviderContainer();
        addTearDown(container.dispose);
        // Seed containerExtracted = true in runtime status so sheet enters live pairing mode immediately
        container.read(appProvider.notifier).state = container.read(appProvider).copyWith(
              nativeRuntimeStatus: const NativeRuntimeStatus(
                initialized: true,
                containerExtracted: true,
                installedToolkits: ['core-node', 'android-adb'],
              ),
            );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
              home: const Scaffold(
                body: SingleChildScrollView(child: PermissionsCenterView()),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Open Wireless ADB Direct Pairing Sheet
        await tester.tap(find.byKey(const ValueKey('tile-wireless-adb-pair')));
        await tester.pumpAndSettle();

        expect(find.textContaining('已自动发现配对端口 :39123'), findsOneWidget);

        // Enter 6-digit pairing code in sheet and pair
        await tester.enterText(find.byKey(const ValueKey('input-adb-pair-code')), '482915');
        await tester.tap(find.byKey(const ValueKey('btn-submit-manual-adb-pair')));
        await tester.pumpAndSettle();

        expect(lastPairedCode, '482915');
        expect(lastPairedPort, 39123);
        expect(find.textContaining('本机无线 ADB 已连接 (127.0.0.1:41555)'), findsOneWidget);

        // Tap 1-Tap Grant All System Permissions directly inside the connected sheet
        await tester.tap(find.byKey(const ValueKey('sheet-adb-grant-all')));
        await tester.pumpAndSettle();

        expect(find.text('已开启 6 / 6 项系统权限'), findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
        debugDefaultTargetPlatformOverride = null;
      },
    );

    testWidgets(
      'Frozen Shizuku on Android 17 (SDK 37) shows unhealthy warning, SDK 37 app-list note, and supports offline WRITE_SECURE_SETTINGS self-heal',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;

        var a11yEnabled = false;
        var selfHealCalls = 0;

        Map<String, Object?> buildPermsMap() => {
              'accessibilityEnabled': a11yEnabled,
              'accessibilitySettingEnabled': true,
              'accessibilitySystemBound': a11yEnabled,
              'overlayGranted': true,
              'allFilesGranted': true,
              'batteryOptIgnored': true,
              'backgroundRestricted': false,
              'engineServiceActive': true,
              'notificationsGranted': true,
              'microphoneGranted': true,
              'shizukuInstalled': true,
              'shizukuRunning': true,
              'shizukuAuthorized': true,
              'shizukuHealthy': false,
              'writeSecureSettingsGranted': true,
              'adbPrivilegeReady': false,
              'activePrivilegeChannel': 'none',
              'sdkInt': 37,
            };

        Map<String, Object?> buildAdbMap() => {
              'sdkInt': 37,
              'wirelessPairingSupported': true,
              'developerOptionsEnabled': true,
              'containerExtracted': true,
              'containerAdbReady': true,
              'hasSavedKeypair': true,
              'writeSecureSettingsGranted': true,
              'sdk37ShizukuAppListBug': true,
              'shizukuInstalled': true,
              'shizukuRunning': true,
              'shizukuAuthorized': true,
              'shizukuHealthy': false,
              'shizukuShellHealthy': false,
              'shizukuUid': 2000,
              'shizukuPrivilegeMode': 'shell',
              'adbConnected': false,
              'privilegeReady': false,
              'activeChannel': 'none',
              'lastError': 'Shizuku 服务进程无响应（OriginOS 后台冻结）',
            };

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, (call) async {
          switch (call.method) {
            case 'permissions.status':
              return buildPermsMap();
            case 'safety.status':
              return <String, Object?>{'policy': 'ask', 'audit': const <Object?>[]};
            case 'adb.status':
              return buildAdbMap();
            case 'permissions.grantAllViaAdb':
              selfHealCalls++;
              a11yEnabled = true;
              return <String, Object?>{
                'ok': true,
                'channel': 'secure_settings',
                'channelLabel': '本机持久化安全设置权限',
                'permissions': buildPermsMap(),
                'status': buildAdbMap(),
              };
            default:
              return null;
          }
        });

        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
              home: const Scaffold(
                body: SingleChildScrollView(child: PermissionsCenterView()),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('banner-shizuku-unhealthy')), findsOneWidget);
        expect(find.text('响应异常'), findsOneWidget);
        expect(find.textContaining('Android 17 (SDK 37) 变更了系统 IPackageManager 接口'), findsOneWidget);
        expect(find.text('一键自动修复无障碍（免连 ADB）'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('perm-cta-adb-grant-all')));
        await tester.pumpAndSettle();

        expect(selfHealCalls, 1);
        expect(find.text('已开启 6 / 6 项系统权限'), findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
        debugDefaultTargetPlatformOverride = null;
      },
    );
  });
}
