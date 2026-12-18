import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/onboarding/onboarding_page.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:grassbag/ui/terminal/terminal_page.dart';

const _nativeChannel = MethodChannel('dev.grassbag/native');
const _nativeEventChannel = MethodChannel('dev.grassbag/native_events');
const _captureDir = '/tmp/gb-r9-b1-shots';
const List<String> _kFallbackFamilies = ['HiraginoSansGB', 'ArialUnicode'];
bool _fontsLoaded = false;

bool get _shouldCapture => Platform.environment['GB_R9_B1_CAPTURE'] == '1';

Future<void> _loadMacOsFontsForCapture() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> loadSingle(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return;
    try {
      final bytes = await f.readAsBytes();
      final loader = FontLoader(family)
        ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
    } catch (_) {}
  }

  Future<void> loadFamilyWithCjk(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = 0;
    for (final path in paths) {
      final f = File(path);
      if (!f.existsSync()) continue;
      try {
        final bytes = await f.readAsBytes();
        loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
        added++;
      } catch (_) {}
    }
    if (added > 0) {
      try {
        await loader.load();
      } catch (_) {}
    }
  }

  const sansWithCjk = [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ];
  await loadFamilyWithCjk('Roboto', sansWithCjk);
  await loadFamilyWithCjk('.AppleSystemUIFont', sansWithCjk);
  await loadFamilyWithCjk('CupertinoSystemText', sansWithCjk);
  await loadFamilyWithCjk('CupertinoSystemDisplay', sansWithCjk);
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('SF Mono', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('Menlo', '/System/Library/Fonts/Menlo.ttc');
  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle('ArialUnicode', '/System/Library/Fonts/Supplemental/Arial Unicode.ttf');

  final pkgConfig = File('.dart_tool/package_config.json');
  if (pkgConfig.existsSync()) {
    try {
      final raw = jsonDecode(await pkgConfig.readAsString());
      if (raw is Map && raw['packages'] is List) {
        for (final entry in raw['packages'] as List) {
          if (entry is Map && entry['name'] == 'cupertino_icons') {
            final rootUri = entry['rootUri']?.toString();
            if (rootUri != null && rootUri.isNotEmpty) {
              final uri = Uri.parse(rootUri);
              final pkgDir = uri.scheme == 'file'
                  ? Directory.fromUri(uri)
                  : Directory(pkgConfig.parent.uri.resolve(rootUri).toFilePath());
              final ttf = File('${pkgDir.path}/assets/CupertinoIcons.ttf');
              if (ttf.existsSync()) {
                await loadSingle('packages/cupertino_icons/CupertinoIcons', ttf.path);
                await loadSingle('CupertinoIcons', ttf.path);
              }
            }
          }
        }
      }
    } catch (_) {}
  }
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 420));
}

Future<void> _saveShot(WidgetTester tester, GlobalKey boundaryKey, String fileName) async {
  if (!_shouldCapture) return;
  final dir = Directory(_captureDir);
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }
  await tester.runAsync(() async {
    final boundary = boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) {
      throw StateError('Missing RepaintBoundary for $fileName');
    }
    final image = await boundary.toImage(pixelRatio: 2.0);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    if (byteData == null) {
      throw StateError('Failed to encode PNG for $fileName');
    }
    File('${dir.path}/$fileName').writeAsBytesSync(byteData.buffer.asUint8List());
  });
}

ThemeData _buildTheme(Brightness brightness) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final base = tokens.toMaterialTheme();
  if (!_shouldCapture) return base;
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamilyFallback: _kFallbackFamilies),
    primaryTextTheme: base.primaryTextTheme.apply(fontFamilyFallback: _kFallbackFamilies),
  );
}

void _mockIosRuntimeStatus(
  TestDefaultBinaryMessenger messenger, {
  String executorMode = 'nodemobile-only',
  bool initialized = false,
  bool hasBundledRuntimePayloads = false,
  bool containerExtracted = true,
}) {
  messenger.setMockMethodCallHandler(_nativeEventChannel, (call) async => null);
  messenger.setMockMethodCallHandler(_nativeChannel, (call) async {
    switch (call.method) {
      case 'runtime.status':
        final totalBytes = hasBundledRuntimePayloads ? 0 : 52428800;
        return <String, Object?>{
          'ok': true,
          'localSetupState': 'available',
          'initialized': initialized,
          'engineRunning': initialized,
          'engineState': initialized ? 'running' : 'stopped',
          'containerExtracted': containerExtracted,
          'activeSlot': 'a',
          'executorMode': executorMode,
          'configuredExecutorMode': executorMode,
          'containerVersion': executorMode == 'nodemobile-only'
              ? 'NodeMobile 24 (轻量模式)'
              : 'Alpine 3.21 + NodeMobile 24',
          'hasBundledRuntimePayloads': hasBundledRuntimePayloads,
          'hasPartialDownload': false,
          'bootstrapActive': false,
          'runtimeDelivery': hasBundledRuntimePayloads ? 'bundled' : 'remote',
          'runtimeReleaseTag': 'ios-runtime-arm64-r2',
          'dshBootstrapVersion': '0.3.0-rc.2',
          'runtimeTotalBytes': totalBytes,
          'runtimeDownloadBytes': totalBytes,
          'isMeteredNetwork': false,
          'rebuildToken': '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
        };
      case 'terminal.startLocal':
        return <String, Object?>{
          'ok': false,
          'error': '当前版本为轻量化模式（已默认关闭 iSH），如需终端命令请连接远程主机',
        };
      default:
        return null;
    }
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    if (_shouldCapture) {
      await _loadMacOsFontsForCapture();
    }
  });

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  tearDown(() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_nativeChannel, null);
    messenger.setMockMethodCallHandler(_nativeEventChannel, null);
    debugDefaultTargetPlatformOverride = null;
    GrassBagStorage.instance.resetCacheForTest();
  });

  testWidgets('SettingsPage renders nodemobile-only copy and disables apk install', (tester) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    addTearDown(tester.view.reset);

    _mockIosRuntimeStatus(
      tester.binding.defaultBinaryMessenger,
      executorMode: 'nodemobile-only',
      initialized: false,
      hasBundledRuntimePayloads: false,
    );

    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.frosted);
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    final boundaryKey = GlobalKey();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: _buildTheme(Brightness.light),
          home: RepaintBoundary(
            key: boundaryKey,
            child: SettingsPage(
              initialSection: SettingsSection.hosts,
              initialHostDetailId: 'local',
              onOpenWebUi: () {},
            ),
          ),
        ),
      ),
    );
    await _settle(tester);

    // Ensure the architecture & toolchain sections are visible for both assertions and shot.
    final noticeFinder = find.byKey(const ValueKey('settings-lightweight-toolchain-notice'));
    await tester.scrollUntilVisible(
      noticeFinder,
      280,
      scrollable: find.byType(Scrollable).first,
    );
    await _settle(tester);

    expect(find.text('NodeMobile 24'), findsWidgets);
    expect(find.textContaining('iSH + NodeMobile'), findsNothing);
    expect(find.textContaining('Alpine 3.21 + NodeMobile 24'), findsNothing);
    expect(find.textContaining('重装 Alpine'), findsNothing);
    expect(find.text('保留 /root 重建本机引擎'), findsOneWidget);
    expect(find.text('轻量模式说明'), findsOneWidget);
    expect(
      find.textContaining('当前为轻量模式（未启用 iSH），如需完整 Linux 终端与命令行工具请连接配对 Mac/Linux 主机'),
      findsOneWidget,
    );
    expect(find.text('安装'), findsNothing);

    await _saveShot(tester, boundaryKey, 'settings_lightweight_iphone.png');

    // Tapping the action button opens the real host sheet.
    await tester.tap(find.byKey(const ValueKey('settings-lightweight-connect-host-btn')));
    await _settle(tester);
    expect(find.text('切换主机'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('SettingsPage renders iPadOS split view in nodemobile-only mode', (tester) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(1024 * 2, 768 * 2);
    addTearDown(tester.view.reset);

    _mockIosRuntimeStatus(
      tester.binding.defaultBinaryMessenger,
      executorMode: 'nodemobile-only',
      initialized: true,
      hasBundledRuntimePayloads: false,
    );

    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.frosted);
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    final boundaryKey = GlobalKey();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: _buildTheme(Brightness.light),
          home: RepaintBoundary(
            key: boundaryKey,
            child: SettingsPage(
              initialSection: SettingsSection.hosts,
              initialHostDetailId: 'local',
              onOpenWebUi: () {},
            ),
          ),
        ),
      ),
    );
    await _settle(tester);

    final noticeFinder = find.byKey(const ValueKey('settings-lightweight-toolchain-notice'));
    await tester.scrollUntilVisible(
      noticeFinder,
      280,
      scrollable: find.byType(Scrollable).last,
    );
    await _settle(tester);

    expect(find.text('轻量模式说明'), findsOneWidget);
    expect(find.text('安装'), findsNothing);
    await _saveShot(tester, boundaryKey, 'settings_lightweight_ipad.png');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('TerminalPage shows calm non-error guidance in nodemobile-only mode (iPhone light)',
      (tester) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    addTearDown(tester.view.reset);

    _mockIosRuntimeStatus(
      tester.binding.defaultBinaryMessenger,
      executorMode: 'nodemobile-only',
      initialized: true,
    );

    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.frosted);
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    final boundaryKey = GlobalKey();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: _buildTheme(Brightness.light),
          home: RepaintBoundary(
            key: boundaryKey,
            child: const TerminalPage(),
          ),
        ),
      ),
    );
    await _settle(tester);

    expect(find.text('NodeMobile 24 · 轻量模式'), findsOneWidget);
    expect(find.text('本机未启用交互式终端'), findsOneWidget);
    expect(find.text('连接远程主机'), findsOneWidget);
    expect(find.textContaining('启动本机 Shell 失败'), findsNothing);

    await _saveShot(tester, boundaryKey, 'terminal_lightweight_iphone.png');

    // Tapping opens the real remote pairing sheet.
    await tester.tap(find.byKey(const ValueKey('term-lightweight-connect-remote-btn')));
    await _settle(tester);
    expect(find.text('连接电脑'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('TerminalPage iPad dark shows host switch & pair new when remote host exists',
      (tester) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(1024 * 2, 768 * 2);
    addTearDown(tester.view.reset);

    _mockIosRuntimeStatus(
      tester.binding.defaultBinaryMessenger,
      executorMode: 'nodemobile-only',
      initialized: true,
    );

    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.frosted);
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    ctrl.state = ctrl.state.copyWith(
      hosts: [
        ctrl.state.localHost,
        const ManagedHost(
          id: 'remote-mac',
          name: 'Mac Studio',
          address: 'http://192.168.1.24:3080',
          online: true,
          bridged: true,
          latency: '8ms',
          isLocal: false,
        ),
      ],
    );
    final boundaryKey = GlobalKey();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: _buildTheme(Brightness.dark),
          home: RepaintBoundary(
            key: boundaryKey,
            child: const TerminalPage(),
          ),
        ),
      ),
    );
    await _settle(tester);

    expect(find.text('切换远程主机'), findsOneWidget);
    expect(find.text('配对新电脑'), findsOneWidget);
    await _saveShot(tester, boundaryKey, 'terminal_lightweight_ipad_dark.png');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('ChatEmptyState shows NodeMobile 24 · 轻量模式 when executorMode is nodemobile-only',
      (tester) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(820 * 2, 1180 * 2);
    addTearDown(tester.view.reset);

    _mockIosRuntimeStatus(
      tester.binding.defaultBinaryMessenger,
      executorMode: 'nodemobile-only',
      initialized: false,
      hasBundledRuntimePayloads: false,
    );

    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.frosted);
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    final boundaryKey = GlobalKey();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: _buildTheme(Brightness.light),
          home: RepaintBoundary(
            key: boundaryKey,
            child: Scaffold(
              body: ChatEmptyState(onSuggestionTap: (_) {}),
            ),
          ),
        ),
      ),
    );
    await _settle(tester);

    expect(find.textContaining('NodeMobile 24 · 轻量模式'), findsOneWidget);
    expect(find.textContaining('Alpine 3.21'), findsNothing);
    await _saveShot(tester, boundaryKey, 'chat_empty_lightweight_ipad.png');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('OnboardingPage uses 内置本机引擎 when bundled in nodemobile-only mode', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(820, 1180);
    addTearDown(tester.view.reset);

    _mockIosRuntimeStatus(
      tester.binding.defaultBinaryMessenger,
      executorMode: 'nodemobile-only',
      initialized: false,
      hasBundledRuntimePayloads: true,
    );

    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: _buildTheme(Brightness.light),
          home: const OnboardingPage(isFirstLaunch: true),
        ),
      ),
    );
    await _settle(tester);
    await tester.tap(find.text('开始配置'));
    await _settle(tester);

    expect(find.text('内置本机引擎'), findsOneWidget);
    expect(find.text('内置 Alpine'), findsNothing);
    expect(find.textContaining('iSH + NodeMobile 双层架构'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('grassbag_sheets dialogs use 本机引擎 / NodeMobile 运行环境 in nodemobile-only mode',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(430, 932);
    addTearDown(tester.view.reset);

    _mockIosRuntimeStatus(
      tester.binding.defaultBinaryMessenger,
      executorMode: 'nodemobile-only',
      initialized: true,
      hasBundledRuntimePayloads: false,
    );

    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp(
          theme: _buildTheme(Brightness.light),
          home: Scaffold(
            body: Consumer(
              builder: (ctx, ref, _) => Column(
                children: [
                  TextButton(
                    onPressed: () => triggerLocalRuntimeBootstrapWithGuard(
                      ctx,
                      ref,
                      rebuild: true,
                    ),
                    child: const Text('trigger-rebuild'),
                  ),
                  TextButton(
                    onPressed: () => triggerLocalRuntimeBootstrapWithGuard(
                      ctx,
                      ref,
                      requireConfirmForRemote: true,
                    ),
                    child: const Text('trigger-download'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await _settle(tester);

    await tester.tap(find.text('trigger-rebuild'));
    await _settle(tester);
    expect(find.text('保留 /root 重建本机引擎？'), findsOneWidget);
    expect(find.textContaining('Alpine'), findsNothing);
    await tester.tap(find.text('取消'));
    await _settle(tester);

    await tester.tap(find.text('trigger-download'));
    await _settle(tester);
    expect(find.textContaining('NodeMobile 运行环境（轻量模式）'), findsOneWidget);
    expect(find.textContaining('Alpine'), findsNothing);
    await tester.tap(find.text('暂不下载'));
    await _settle(tester);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });
}
