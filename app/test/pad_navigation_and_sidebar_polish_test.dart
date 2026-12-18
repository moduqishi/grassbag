import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/kernel/dsh/dsh_kernel_adapter.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_page_transitions.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _macFontsLoaded = false;

Future<void> _loadRealMacOsFontsIfPresent() async {
  if (_macFontsLoaded) return;
  _macFontsLoaded = true;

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

  await loadSingle('Roboto', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('.AppleSystemUIFont', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemText', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemDisplay', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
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
            break;
          }
        }
      }
    } catch (_) {}
  }

  final candidateMaterialPaths = <String>[
    if (Platform.environment['FLUTTER_ROOT'] != null)
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    '/Users/cake/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ];
  var dir = File(Platform.resolvedExecutable).parent;
  for (var i = 0; i < 8; i++) {
    candidateMaterialPaths.add(
      '${dir.path}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    );
    candidateMaterialPaths.add(
      '${dir.path}/artifacts/material_fonts/MaterialIcons-Regular.otf',
    );
    if (dir.parent.path == dir.path) break;
    dir = dir.parent;
  }
  for (final p in candidateMaterialPaths) {
    if (File(p).existsSync()) {
      await loadSingle('MaterialIcons', p);
      break;
    }
  }
}

ThemeData _buildTheme(Brightness brightness, {bool realFonts = false}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final base = tokens.toMaterialTheme();
  if (!realFonts) return base;
  return base.copyWith(
    textTheme: base.textTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: const ['HiraginoSansGB', 'ArialUnicode'],
    ),
  );
}

Future<void> _captureBoundaryPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String outPath, {
  double pixelRatio = 2.0,
}) async {
  final boundary = boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final img = await tester.runAsync(() => boundary.toImage(pixelRatio: pixelRatio));
  final data = await tester.runAsync(() => img!.toByteData(format: ui.ImageByteFormat.png));
  final f = File(outPath);
  f.parent.createSync(recursive: true);
  f.writeAsBytesSync(data!.buffer.asUint8List());
  img!.dispose();
}

ProviderContainer _makeDisconnectedSettingsContainer({
  required bool isDark,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
}) {
  final container = ProviderContainer();
  final ctrl = container.read(appProvider.notifier);
  ctrl.setGlassTier(tier);
  final local = ctrl.state.localHost.copyWith(
    online: false,
    bridged: false,
    lastError: '连接异常',
  );
  ctrl.state = ctrl.state.copyWith(
    isDark: isDark,
    hosts: [local],
    activeHostId: local.id,
    connectionPhase: ConnectionPhase.disconnected,
    clearLiveCapabilities: true,
  );
  return container;
}

class _TestAltKernelAdapter extends DshKernelAdapter {
  const _TestAltKernelAdapter();

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'nova-kernel',
        displayName: 'Nova Kernel Runtime',
        shortName: 'Nova',
        versionSpec: '@nova/agent',
        defaultCoreVersion: '1.0.0',
        configPathHint: '~/.nova/config.toml',
        installGuide: 'brew install nova',
        bridgePackageName: '@nova/bridge',
        lanTokenPathHint: '~/.nova/token',
        presetPatchYamlPlaceholder: '- insert:\n    - id: nova-preset\n',
      );
}

Widget _buildPadWorkspaceCanvas({required bool isDark}) {
  return GrassBagGlassPage(
    child: Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(28, 22, 28, 28),
          child: Row(
            children: [
              // Simulated floating docked workspace panel
              Container(
                width: 280,
                decoration: ShapeDecoration(
                  color: isDark
                      ? const Color(0xBC10151F)
                      : Colors.white.withValues(alpha: 0.74),
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(24),
                    side: BorderSide(
                      color: isDark
                          ? Colors.white.withValues(alpha: 0.08)
                          : const Color(0x160E1E32),
                      width: 0.5,
                    ),
                  ),
                ),
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            color: isDark
                                ? const Color(0xFF56B0EE).withValues(alpha: 0.22)
                                : const Color(0xFF1F5F87).withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Icon(
                            CupertinoIcons.sparkles,
                            size: 15,
                            color: isDark ? const Color(0xFF56B0EE) : const Color(0xFF1F5F87),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text(
                          'GrassBag',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: isDark ? Colors.white : const Color(0xFF0F1D29),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    for (final item in const [
                      ('架构评审与性能优化', '刚刚 · 运行中', true),
                      ('iPadOS 27 液态玻璃规范', '12 分钟前', false),
                      ('本地引擎升级排查', '昨天', false),
                    ]) ...[
                      Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: ShapeDecoration(
                          color: item.$3
                              ? (isDark
                                  ? const Color(0xFF56B0EE).withValues(alpha: 0.18)
                                  : Colors.white.withValues(alpha: 0.90))
                              : Colors.transparent,
                          shape: RoundedSuperellipseBorder(
                            borderRadius: BorderRadius.circular(13),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              item.$1,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: item.$3 ? FontWeight.w600 : FontWeight.w400,
                                color: isDark ? Colors.white : const Color(0xFF0F1D29),
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              item.$2,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: isDark
                                    ? const Color(0xFF8EA1B8)
                                    : const Color(0xFF5A6E82),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 24),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: GrassBagGlass(
                        tier: GrassBagGlassTier.frosted,
                        borderRadius: 999,
                        height: 40,
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '架构评审与性能优化',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                                color: isDark ? Colors.white : const Color(0xFF0F1D29),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 32),
                    Expanded(
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 640),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'GrassBag 平板主工作台',
                                style: TextStyle(
                                  fontSize: 28,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.5,
                                  color: isDark ? Colors.white : const Color(0xFF0F1D29),
                                ),
                              ),
                              const SizedBox(height: 10),
                              Text(
                                '打开新页面时底层工作区柔和景深后退（scale 1.0 → 0.965），居中浮层自动约束黄金比例宽度与 28pt 连续超椭圆圆角。',
                                style: TextStyle(
                                  fontSize: 15,
                                  height: 1.55,
                                  color: isDark
                                      ? const Color(0xFFA9B9CC)
                                      : const Color(0xFF3A4F61),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

Widget _buildPadSheetDemoBody(BuildContext context) {
  final t = GrassBagTokens.of(context);
  return ListView(
    shrinkWrap: true,
    padding: const EdgeInsets.fromLTRB(22, 8, 22, 24),
    children: [
      Text(
        '快捷连接远程主机',
        style: TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.35,
          color: t.text,
        ),
      ),
      const SizedBox(height: 6),
      Text(
        '平板端采用居中黄金比例光学液态玻璃表单卡片，柔和透出底层工作台极光与景深。',
        style: TextStyle(fontSize: 13.5, height: 1.48, color: t.text2),
      ),
      const SizedBox(height: 18),
      GrassBagNeutralGlassCard(
        borderRadius: 20,
        padding: const EdgeInsets.symmetric(vertical: 4),
        backgroundColor: t.isDark
            ? Colors.white.withValues(alpha: 0.055)
            : Colors.white.withValues(alpha: 0.54),
        borderColor: t.isDark
            ? Colors.white.withValues(alpha: 0.08)
            : Colors.white.withValues(alpha: 0.72),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (idx, row) in const [
              (CupertinoIcons.desktopcomputer, 'StudioMac · 局域网增强模式', '192.168.1.42:3081 · 6ms', Color(0xFF4BA6E8)),
              (CupertinoIcons.cloud_fill, 'Linux Dev Server · SSH 隧道', '10.0.4.18:3081 · 待配对', Color(0xFF48C78E)),
              (CupertinoIcons.qrcode_viewfinder, '扫码或粘贴启动链接配对', '自动识别访问令牌与证书指纹', Color(0xFF8C98F2)),
            ].indexed) ...[
              if (idx > 0)
                Divider(
                  height: 0.5,
                  thickness: 0.5,
                  indent: 62,
                  endIndent: 16,
                  color: t.isDark
                      ? Colors.white.withValues(alpha: 0.07)
                      : const Color(0x120E1E32),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(
                  children: [
                    GrassBagFrostedIconBadge(
                      icon: row.$1,
                      accent: row.$4,
                      size: 34,
                      iconSize: 16.5,
                      borderRadius: 10,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            row.$2,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.15,
                              color: t.text,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            row.$3,
                            style: TextStyle(fontSize: 12.2, color: t.text3),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      CupertinoIcons.chevron_right,
                      size: 13.5,
                      color: t.text3.withValues(alpha: 0.75),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
      const SizedBox(height: 18),
      Row(
        children: [
          Expanded(
            child: GrassBagSecondaryGlassButton(
              label: '稍后再说',
              tier: GrassBagGlassTier.liquid,
              insideGlass: true,
              onTap: () => Navigator.of(context).maybePop(),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: GrassBagPrimaryGlassButton(
              label: '立即连接',
              icon: CupertinoIcons.bolt_fill,
              tier: GrassBagGlassTier.liquid,
              insideGlass: true,
              onTap: () => Navigator.of(context).maybePop(),
            ),
          ),
        ],
      ),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('Apple iPadOS 27 Adaptive Page Transitions Engine', () {
    test('GrassBagPageTransitionsBuilder theme maps every platform and evaluates depth scale cleanly', () {
      final theme = GrassBagPageTransitionsBuilder.theme();
      for (final platform in TargetPlatform.values) {
        expect(
          theme.builders[platform],
          isA<GrassBagPageTransitionsBuilder>(),
          reason: 'Platform $platform must use GrassBagPageTransitionsBuilder',
        );
      }

      // GrassBagTokens wires the unified adaptive transition theme directly
      final matTheme = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme();
      expect(
        matTheme.pageTransitionsTheme.builders[TargetPlatform.android],
        isA<GrassBagPageTransitionsBuilder>(),
      );
      expect(
        matTheme.pageTransitionsTheme.builders[TargetPlatform.iOS],
        isA<GrassBagPageTransitionsBuilder>(),
      );
      expect(
        matTheme.pageTransitionsTheme.builders[TargetPlatform.macOS],
        isA<GrassBagPageTransitionsBuilder>(),
      );

      // Geometry predicates
      expect(GrassBagPageTransitionsBuilder.isPadSize(const Size(1194, 834)), isTrue);
      expect(GrassBagPageTransitionsBuilder.isPadSize(const Size(834, 1194)), isTrue);
      expect(GrassBagPageTransitionsBuilder.isPadSize(const Size(390, 844)), isFalse);
      expect(GrassBagPageTransitionsBuilder.isPadSize(const Size(412, 915)), isFalse);

      // Physics curve & depth recession bounds: 1.0 -> 0.965
      expect(GrassBagPageTransitionsBuilder.evaluateSecondaryScale(0.0), closeTo(1.0, 1e-6));
      expect(
        GrassBagPageTransitionsBuilder.evaluateSecondaryScale(1.0),
        closeTo(GrassBagPageTransitionsBuilder.kPadSecondaryScale, 1e-6),
      );
      final midScale = GrassBagPageTransitionsBuilder.evaluateSecondaryScale(0.4);
      expect(midScale, lessThan(1.0));
      expect(midScale, greaterThan(GrassBagPageTransitionsBuilder.kPadSecondaryScale));

      // Incoming opacity reaches 1.0 well before settling
      expect(GrassBagPageTransitionsBuilder.evaluateIncomingOpacity(0.0), closeTo(0.0, 1e-6));
      expect(GrassBagPageTransitionsBuilder.evaluateIncomingOpacity(0.75), closeTo(1.0, 1e-6));
      expect(GrassBagPageTransitionsBuilder.evaluateIncomingOpacity(1.0), closeTo(1.0, 1e-6));
    });

    testWidgets(
      'GrassBagAdaptivePageRoute uses 360ms/300ms Pad spatial depth transition and 260ms/220ms on Phone',
      (tester) async {
        // 1. Pad viewport (1194x834)
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1194, 834);
        addTearDown(tester.view.reset);

        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(size: Size(1194, 834)),
            child: MaterialApp(
              navigatorKey: navKey,
              theme: _buildTheme(Brightness.dark),
              home: const Scaffold(body: Center(child: Text('Home Pad'))),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final padRoute = GrassBagAdaptivePageRoute<void>(
          builder: (_) => const Scaffold(body: Center(child: Text('Detail Pad'))),
        );
        navKey.currentState!.push(padRoute);
        expect(padRoute.transitionDuration, GrassBagPageTransitionsBuilder.kPadForwardDuration);
        expect(
          padRoute.reverseTransitionDuration,
          GrassBagPageTransitionsBuilder.kPadReverseDuration,
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 140));
        expect(find.text('Home Pad'), findsOneWidget);
        expect(find.text('Detail Pad'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.pumpAndSettle();
        expect(find.text('Detail Pad'), findsOneWidget);
        navKey.currentState!.pop();
        await tester.pumpAndSettle();
        expect(find.text('Home Pad'), findsOneWidget);

        // 2. Phone viewport (390x844)
        tester.view.physicalSize = const Size(390, 844);
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(size: Size(390, 844)),
            child: MaterialApp(
              navigatorKey: navKey,
              theme: _buildTheme(Brightness.dark),
              home: const Scaffold(body: Center(child: Text('Home Phone'))),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final phoneRoute = GrassBagAdaptivePageRoute<void>(
          builder: (_) => const Scaffold(body: Center(child: Text('Detail Phone'))),
        );
        navKey.currentState!.push(phoneRoute);
        expect(phoneRoute.transitionDuration, GrassBagPageTransitionsBuilder.kPhoneForwardDuration);
        expect(
          phoneRoute.reverseTransitionDuration,
          GrassBagPageTransitionsBuilder.kPhoneReverseDuration,
        );
        await tester.pumpAndSettle();
        expect(find.text('Detail Phone'), findsOneWidget);
      },
    );

    testWidgets(
      'GrassBagAdaptivePageRoute supports iPad interactive left-edge swipe-back',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1194, 834);
        addTearDown(tester.view.reset);

        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(size: Size(1194, 834)),
            child: MaterialApp(
              navigatorKey: navKey,
              theme: _buildTheme(Brightness.dark).copyWith(platform: TargetPlatform.iOS),
              home: const Scaffold(body: Center(child: Text('Base Stage'))),
            ),
          ),
        );
        await tester.pumpAndSettle();

        navKey.currentState!.push(
          GrassBagAdaptivePageRoute<void>(
            builder: (_) => const Scaffold(body: Center(child: Text('Pushed Stage'))),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Pushed Stage'), findsOneWidget);

        // Perform left-edge drag to pop back smoothly
        await tester.flingFrom(const Offset(10, 400), const Offset(680, 0), 1400);
        await tester.pumpAndSettle();
        expect(find.text('Base Stage'), findsOneWidget);
        expect(find.text('Pushed Stage'), findsNothing);
      },
    );

    testWidgets(
      'GrassBagPadSheetRoute presents golden-ratio centered floating card on Pad and bottom sheet on Phone',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1194, 834);
        addTearDown(tester.view.reset);

        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(size: Size(1194, 834)),
            child: MaterialApp(
              navigatorKey: navKey,
              theme: _buildTheme(Brightness.dark),
              home: GrassBagGlassTierScope(
                tier: GrassBagGlassTier.frosted,
                child: const Scaffold(body: Center(child: Text('Sheet Base'))),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        showGrassBagPadSheet<void>(
          navKey.currentContext!,
          title: '连接主机',
          maxWidth: 580,
          builder: _buildPadSheetDemoBody,
        );
        await tester.pumpAndSettle();

        final sheetFinder = find.byKey(const ValueKey('grassbag-pad-sheet-surface'));
        expect(sheetFinder, findsOneWidget);
        final rect = tester.getRect(sheetFinder);
        expect(rect.width, lessThanOrEqualTo(580.5));
        expect(rect.left, greaterThan(200.0), reason: 'Sheet must be centered on Pad, not full-bleed');
        expect((rect.center.dx - 597.0).abs(), lessThanOrEqualTo(2.0));
        expect(find.text('连接主机'), findsOneWidget);

        // Close button dismisses cleanly
        await tester.tap(find.byTooltip('关闭'));
        await tester.pumpAndSettle();
        expect(sheetFinder, findsNothing);
      },
    );
  });

  group('Apple iPadOS 27 Floating Liquid Glass Sidebar & Split Settings', () {
    testWidgets(
      'Pad Settings renders floating inset glass sidebar with zero top clipping, zero plastic group boxes, smooth section switching, and collapse/expand',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1194, 834);
        addTearDown(tester.view.reset);

        final container = _makeDisconnectedSettingsContainer(isDark: true);
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MediaQuery(
              data: const MediaQueryData(
                size: Size(1194, 834),
                viewPadding: EdgeInsets.only(top: 24, bottom: 20),
                padding: EdgeInsets.only(top: 24, bottom: 20),
                platformBrightness: Brightness.dark,
              ),
              child: MaterialApp(
                theme: _buildTheme(Brightness.dark),
                home: GrassBagGlassTierScope(
                  tier: GrassBagGlassTier.frosted,
                  child: SettingsPage(
                    initialSection: SettingsSection.general,
                    onOpenWebUi: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 1. Floating inset Liquid Glass sidebar has real inset margins & golden-ratio width (280–305pt)
        final sidebarFinder = find.byKey(const ValueKey('settings-floating-glass-sidebar'));
        expect(sidebarFinder, findsOneWidget);
        final sidebarRect = tester.getRect(sidebarFinder);
        expect(sidebarRect.left, greaterThanOrEqualTo(13.5));
        expect(sidebarRect.top, greaterThanOrEqualTo(23.5));
        expect(sidebarRect.width, greaterThanOrEqualTo(280.0));

        // 2. Top account row is NEVER clipped under the top edge or header
        final accountFinder = find.byKey(const ValueKey('settings-hero-account-row'));
        expect(accountFinder, findsOneWidget);
        final accountRect = tester.getRect(accountFinder);
        expect(accountRect.top, greaterThan(sidebarRect.top + 80.0));

        // 3. ZERO plastic outer group cards inside the floating split sidebar
        expect(
          find.descendant(of: sidebarFinder, matching: find.byType(GrassBagGroupedSection)),
          findsNothing,
        );
        expect(
          find.descendant(of: sidebarFinder, matching: find.byType(GrassBagCard)),
          findsNothing,
        );

        // 4. Selected indicator rail is present and right floating Liquid Glass header is preserved
        expect(find.byKey(const ValueKey('settings-split-selected-rail')), findsOneWidget);
        expect(find.byKey(const ValueKey('settings-detail-title-pill')), findsOneWidget);
        expect(find.byType(GrassBagSplitDetailSwitcher), findsOneWidget);

        // 5. Switch category in sidebar -> smooth detail switch & unified GrassBagNeutralGlassCard
        await tester.tap(find.descendant(of: sidebarFinder, matching: find.text('外观与主题')));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('settings-detail-title-pill')),
            matching: find.text('外观与主题'),
          ),
          findsOneWidget,
        );
        expect(find.byType(GrassBagNeutralGlassCard), findsWidgets);

        // 6. Collapse and re-expand floating sidebar smoothly
        await tester.tap(find.byKey(const ValueKey('settings-sidebar-toggle-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('settings-sidebar-expand-btn')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('settings-sidebar-expand-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('settings-sidebar-toggle-btn')), findsOneWidget);

        // 7. Non-DSH kernel decoupling holds on Pad Split-View (zero DSH hardcoding!)
        container.read(appProvider.notifier).state = container.read(appProvider).copyWith(
              kernel: const _TestAltKernelAdapter(),
            );
        await tester.pumpAndSettle();
        expect(find.text('Nova 账号'), findsOneWidget);
        expect(find.text('Nova 核心设置'), findsOneWidget);
        expect(find.text('Nova 能力与扩展'), findsOneWidget);
        expect(
          find.descendant(of: sidebarFinder, matching: find.textContaining('DSH')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'Tablet docked SessionsSidebar floats inside rounded Liquid Glass panel with zero overflow',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1194, 834);
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(glassTier: GrassBagGlassTier.frosted);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MediaQuery(
              data: const MediaQueryData(
                size: Size(1194, 834),
                viewPadding: EdgeInsets.only(top: 20, bottom: 16),
                platformBrightness: Brightness.dark,
              ),
              child: MaterialApp(
                theme: _buildTheme(Brightness.dark),
                home: GrassBagGlassTierScope(
                  tier: GrassBagGlassTier.frosted,
                  child: Scaffold(
                    body: SizedBox(
                      width: 280,
                      height: 834,
                      child: SessionsSidebar(
                        isTabletDocked: true,
                        dockedWidth: 280,
                        onOpenTerminal: () {},
                        onOpenFeatures: () {},
                        onOpenSettings: () {},
                        onOpenHostsSettings: () {},
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final dockFinder = find.byKey(const ValueKey('sessions-floating-docked-sidebar'));
        expect(dockFinder, findsOneWidget);
        final rect = tester.getRect(dockFinder);
        expect(rect.left, greaterThanOrEqualTo(7.5));
        expect(rect.top, greaterThanOrEqualTo(19.5));
      },
    );
  });

  testWidgets('2x real-font Pad visual verification capture (enabled via PAD_COMPARE_CAPTURE_DIR)', (tester) async {
    final captureDir = Platform.environment['PAD_COMPARE_CAPTURE_DIR'] ?? '';
    if (captureDir.isEmpty) return;

    await tester.runAsync(_loadRealMacOsFontsIfPresent);
    // Activate PR #167 full Android-parity optical Liquid Glass GLSL shader engine!
    GrassBagGlassConfig.webOpticalEngineOverrideForTesting = true;
    addTearDown(() {
      GrassBagGlassConfig.webOpticalEngineOverrideForTesting = null;
    });
    await tester.runAsync(GrassBagWebLiquidGlassEngine.warmUp);

    const ipadSize = Size(1194, 834);
    tester.view.devicePixelRatio = 2.0;
    tester.view.physicalSize = ipadSize * 2.0;
    addTearDown(tester.view.reset);

    Future<void> clearScene() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      // Drain any ancestor-lookup notice from PR #167's GrassBagWebBackdropScope
      // teardown during synthetic single-test widget tree swaps.
      while (tester.takeException() != null) {}
    }

    Future<void> settleOpticalGlass() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
    }

    // 1. AFTER Settings Split-View Dark (1194x834 @2x, PR #167 Liquid Glass + Account/General)
    final darkContainer = _makeDisconnectedSettingsContainer(
      isDark: true,
      tier: GrassBagGlassTier.liquid,
    );
    addTearDown(darkContainer.dispose);
    final darkKey = GlobalKey();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: darkContainer,
        child: RepaintBoundary(
          key: darkKey,
          child: MediaQuery(
            data: const MediaQueryData(
              size: ipadSize,
              devicePixelRatio: 2.0,
              viewPadding: EdgeInsets.only(top: 24, bottom: 20),
              padding: EdgeInsets.only(top: 24, bottom: 20),
              platformBrightness: Brightness.dark,
            ),
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: _buildTheme(Brightness.dark, realFonts: true),
              home: GrassBagGlassTierScope(
                tier: GrassBagGlassTier.liquid,
                child: SettingsPage(
                  initialSection: SettingsSection.appearance,
                  onOpenWebUi: () {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, darkKey, '$captureDir/settings_dark_appearance_after.png');

    // Also capture General section Dark for direct apples-to-apples comparison
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('settings-floating-glass-sidebar')),
        matching: find.text('通用与对话'),
      ),
    );
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, darkKey, '$captureDir/settings_dark_after.png');

    // 2. AFTER Settings Split-View Light (1194x834 @2x, PR #167 Liquid Glass)
    await clearScene();
    final lightContainer = _makeDisconnectedSettingsContainer(
      isDark: false,
      tier: GrassBagGlassTier.liquid,
    );
    addTearDown(lightContainer.dispose);
    final lightKey = GlobalKey();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: lightContainer,
        child: RepaintBoundary(
          key: lightKey,
          child: MediaQuery(
            data: const MediaQueryData(
              size: ipadSize,
              devicePixelRatio: 2.0,
              viewPadding: EdgeInsets.only(top: 24, bottom: 20),
              padding: EdgeInsets.only(top: 24, bottom: 20),
              platformBrightness: Brightness.light,
            ),
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: _buildTheme(Brightness.light, realFonts: true),
              home: GrassBagGlassTierScope(
                tier: GrassBagGlassTier.liquid,
                child: SettingsPage(
                  initialSection: SettingsSection.appearance,
                  onOpenWebUi: () {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, lightKey, '$captureDir/settings_light_appearance_after.png');

    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('settings-floating-glass-sidebar')),
        matching: find.text('通用与对话'),
      ),
    );
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, lightKey, '$captureDir/settings_light_after.png');

    // 3. AFTER Pad Page Push Transition Mid-Frame Dark (0.965 receding base + optical glide incoming)
    await clearScene();
    final transNavKey = GlobalKey<NavigatorState>();
    final transKey = GlobalKey();
    final transContainer = _makeDisconnectedSettingsContainer(
      isDark: true,
      tier: GrassBagGlassTier.liquid,
    );
    addTearDown(transContainer.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: transContainer,
        child: RepaintBoundary(
          key: transKey,
          child: MediaQuery(
            data: const MediaQueryData(
              size: ipadSize,
              devicePixelRatio: 2.0,
              viewPadding: EdgeInsets.only(top: 24, bottom: 20),
              padding: EdgeInsets.only(top: 24, bottom: 20),
              platformBrightness: Brightness.dark,
            ),
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              navigatorKey: transNavKey,
              theme: _buildTheme(Brightness.dark, realFonts: true),
              home: GrassBagGlassTierScope(
                tier: GrassBagGlassTier.liquid,
                child: _buildPadWorkspaceCanvas(isDark: true),
              ),
            ),
          ),
        ),
      ),
    );
    await settleOpticalGlass();
    transNavKey.currentState!.push(
      GrassBagAdaptivePageRoute<void>(
        builder: (_) => GrassBagGlassTierScope(
          tier: GrassBagGlassTier.liquid,
          child: SettingsPage(
            initialSection: SettingsSection.appearance,
            onOpenWebUi: () {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 95));
    await _captureBoundaryPng(tester, transKey, '$captureDir/transition_after_dark.png');

    // 4. AFTER Pad Centered Floating Optical Liquid Glass Form Sheet Dark
    await clearScene();
    final sheetDarkNavKey = GlobalKey<NavigatorState>();
    final sheetDarkKey = GlobalKey();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: transContainer,
        child: RepaintBoundary(
          key: sheetDarkKey,
          child: MediaQuery(
            data: const MediaQueryData(
              size: ipadSize,
              devicePixelRatio: 2.0,
              viewPadding: EdgeInsets.only(top: 24, bottom: 20),
              padding: EdgeInsets.only(top: 24, bottom: 20),
              platformBrightness: Brightness.dark,
            ),
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              navigatorKey: sheetDarkNavKey,
              theme: _buildTheme(Brightness.dark, realFonts: true),
              home: GrassBagGlassTierScope(
                tier: GrassBagGlassTier.liquid,
                child: _buildPadWorkspaceCanvas(isDark: true),
              ),
            ),
          ),
        ),
      ),
    );
    await settleOpticalGlass();
    showGrassBagPadSheet<void>(
      sheetDarkNavKey.currentContext!,
      title: '连接主机',
      maxWidth: 580,
      glassTier: GrassBagGlassTier.liquid,
      builder: _buildPadSheetDemoBody,
    );
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, sheetDarkKey, '$captureDir/sheet_after_dark.png');

    // 5. AFTER Pad Centered Floating Optical Liquid Glass Form Sheet Light
    await clearScene();
    final sheetLightNavKey = GlobalKey<NavigatorState>();
    final sheetLightKey = GlobalKey();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: lightContainer,
        child: RepaintBoundary(
          key: sheetLightKey,
          child: MediaQuery(
            data: const MediaQueryData(
              size: ipadSize,
              devicePixelRatio: 2.0,
              viewPadding: EdgeInsets.only(top: 24, bottom: 20),
              padding: EdgeInsets.only(top: 24, bottom: 20),
              platformBrightness: Brightness.light,
            ),
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              navigatorKey: sheetLightNavKey,
              theme: _buildTheme(Brightness.light, realFonts: true),
              home: GrassBagGlassTierScope(
                tier: GrassBagGlassTier.liquid,
                child: _buildPadWorkspaceCanvas(isDark: false),
              ),
            ),
          ),
        ),
      ),
    );
    await settleOpticalGlass();
    showGrassBagPadSheet<void>(
      sheetLightNavKey.currentContext!,
      title: '连接主机',
      maxWidth: 580,
      glassTier: GrassBagGlassTier.liquid,
      builder: _buildPadSheetDemoBody,
    );
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, sheetLightKey, '$captureDir/sheet_after_light.png');
    await clearScene();
  });
}
