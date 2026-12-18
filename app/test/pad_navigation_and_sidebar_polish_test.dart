import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart'
    show NormalizedTurn, NormalizedUserMessage;
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/kernel/dsh/dsh_kernel_adapter.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_page_transitions.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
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
      fontFamily: 'HiraginoSansGB',
      fontFamilyFallback: const ['Roboto', 'ArialUnicode'],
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
      body: Row(
        children: [
          // Full-height flush Apple iPadOS sidebar (0 outer border, 0 shadow, 0.5px hairline)
          Container(
            width: 292,
            decoration: BoxDecoration(
              color: isDark
                  ? const Color(0xFF0E1624).withValues(alpha: 0.56)
                  : Colors.white.withValues(alpha: 0.54),
              border: Border(
                right: BorderSide(
                  color: GrassBagPageTransitionsBuilder.flushSidebarDividerColor(isDark),
                  width: 0.5,
                ),
              ),
            ),
            padding: const EdgeInsets.fromLTRB(16, 40, 16, 20),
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
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: isDark ? Colors.white : const Color(0xFF0F1D29),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                for (final item in const [
                  ('架构评审与性能优化', '刚刚 · 运行中', true),
                  ('iPadOS 原生分栏规范', '12 分钟前', false),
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
          Expanded(
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(28, 22, 28, 28),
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
                                '打开新页面时底层工作区柔和景深后退（scale 1.0 → 0.97），零脏阴影、居中浮层轻盈通透。',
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
            ),
          ),
        ],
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

      // Physics curve & depth recession bounds: 1.0 -> 0.97 (zero muddy edge strip!)
      expect(GrassBagPageTransitionsBuilder.kPadSecondaryScale, closeTo(0.97, 1e-6));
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

      // Flush sidebar native Apple corner radii (12–14pt capsule + 8pt HIG icon) & 0.5px divider
      expect(GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius, inInclusiveRange(12.0, 14.0));
      expect(GrassBagPageTransitionsBuilder.kPadSidebarIconRadius, closeTo(8.0, 1e-6));
      expect(GrassBagPageTransitionsBuilder.concentricRadius(26.0, 12.0), closeTo(14.0, 1e-6));
      expect(GrassBagPageTransitionsBuilder.concentricRadius(14.0, 6.0), closeTo(8.0, 1e-6));
      expect(GrassBagPageTransitionsBuilder.concentricRadius(12.0, 10.0), closeTo(8.0, 1e-6));
      expect(
        GrassBagPageTransitionsBuilder.flushSidebarDividerColor(true).a,
        closeTo(0.08, 0.01),
      );
      expect(
        GrassBagPageTransitionsBuilder.flushSidebarDividerColor(false).a,
        closeTo(0.07, 0.01),
      );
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

        // Zero heavy dark left-edge shadow strip during mid-flight Push transition!
        final midFlightBoxes = tester.widgetList<DecoratedBox>(find.byType(DecoratedBox));
        for (final box in midFlightBoxes) {
          final deco = box.decoration;
          if (deco is ShapeDecoration && deco.shadows != null) {
            expect(deco.shadows, isEmpty);
          }
        }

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
      'Pad spatial depth transition uses FadeTransition instead of full-screen Opacity and matches exact forward/reverse curves',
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
              home: const Scaffold(body: Center(child: Text('Fade Base'))),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final padRoute = GrassBagAdaptivePageRoute<void>(
          builder: (_) => const Scaffold(body: Center(child: Text('Fade Detail'))),
        );
        navKey.currentState!.push(padRoute);

        // Early forward frame (inside kPadIncomingFadeCutoff window)
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 36));
        final forwardT = padRoute.animation!.value;
        final expectedForwardOpacity = GrassBagPageTransitionsBuilder.evaluateIncomingOpacity(forwardT);
        expect(expectedForwardOpacity, greaterThan(0.0));
        expect(expectedForwardOpacity, lessThan(1.0));

        final detailText = find.text('Fade Detail');
        final fadeFinder = find.ancestor(of: detailText, matching: find.byType(FadeTransition));
        expect(fadeFinder, findsWidgets);
        final closestFade = tester.widget<FadeTransition>(fadeFinder.first);
        expect(closestFade.opacity.value, closeTo(expectedForwardOpacity, 1e-6));

        // No Opacity widget wrapping the pushed page inside the transition
        final opacityFinder = find.ancestor(of: detailText, matching: find.byType(Opacity));
        expect(opacityFinder, findsNothing);

        await tester.pumpAndSettle();
        expect(tester.widget<FadeTransition>(fadeFinder.first).opacity.value, closeTo(1.0, 1e-6));

        // Reverse frame near dismissal (inside kPadIncomingFadeCutoff window)
        navKey.currentState!.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));
        final reverseT = padRoute.animation!.value;
        final expectedReverseOpacity = GrassBagPageTransitionsBuilder.evaluateIncomingOpacity(
          reverseT,
          reverse: true,
        );
        expect(expectedReverseOpacity, greaterThan(0.0));
        expect(expectedReverseOpacity, lessThan(1.0));
        expect(
          tester.widget<FadeTransition>(fadeFinder.first).opacity.value,
          closeTo(expectedReverseOpacity, 1e-6),
        );

        await tester.pumpAndSettle();
        expect(find.text('Fade Detail'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'GrassBagPadSheetRoute supports Form/Page Sheet sizing, pull-down drag dismiss, Esc key dismiss, and Phone fallback',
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

        // 1. Form Sheet centered + close button + ZERO muddy dark-mode drop shadow
        showGrassBagPadSheet<void>(
          navKey.currentContext!,
          title: '连接主机',
          sheetStyle: GrassBagPadSheetStyle.formSheet,
          maxWidth: 580,
          builder: _buildPadSheetDemoBody,
        );
        await tester.pumpAndSettle();

        final sheetFinder = find.byKey(const ValueKey('grassbag-pad-sheet-surface'));
        expect(sheetFinder, findsOneWidget);
        expect(find.byKey(const ValueKey('grassbag-pad-sheet-grabber')), findsOneWidget);
        final rect = tester.getRect(sheetFinder);
        expect(rect.width, lessThanOrEqualTo(580.5));
        expect(rect.left, greaterThan(200.0), reason: 'Form Sheet must be centered on Pad');
        expect((rect.center.dx - 597.0).abs(), lessThanOrEqualTo(2.0));

        // Dark mode Pad sheet outer surface has ZERO drop shadows (pure 0.5px rim + clean barrier!)
        final outerSheetDeco = tester
            .widget<DecoratedBox>(find.byKey(const ValueKey('grassbag-pad-sheet-outer-deco')))
            .decoration as ShapeDecoration;
        expect(outerSheetDeco.shadows, isNull);

        // 2. Pull-down drag gesture on grabber dismisses cleanly!
        await tester.drag(find.byKey(const ValueKey('grassbag-pad-sheet-grabber')), const Offset(0, 180));
        await tester.pumpAndSettle();
        expect(sheetFinder, findsNothing);

        // 3. Page Sheet (820pt) + Esc key dismissal!
        showGrassBagPadSheet<void>(
          navKey.currentContext!,
          title: '高级配置',
          sheetStyle: GrassBagPadSheetStyle.pageSheet,
          doneLabel: '完成',
          builder: _buildPadSheetDemoBody,
        );
        await tester.pumpAndSettle();
        expect(sheetFinder, findsOneWidget);
        expect(find.text('完成'), findsOneWidget);
        final pageRect = tester.getRect(sheetFinder);
        expect(pageRect.width, greaterThan(640.0));
        expect(pageRect.width, lessThanOrEqualTo(820.5));

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(sheetFinder, findsNothing);
      },
    );
  });

  group('Pad v4 Full-Height Flush Sidebar, Settings Back Button & Symmetric HIG Controls', () {
    testWidgets(
      'Pad Settings uses full-height flush sidebar (0 shadow, 0.5px divider), top-left Back button, and removes Done button',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1194, 834);
        addTearDown(tester.view.reset);

        final container = _makeDisconnectedSettingsContainer(isDark: true);
        addTearDown(container.dispose);

        final navKey = GlobalKey<NavigatorState>();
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
                navigatorKey: navKey,
                theme: _buildTheme(Brightness.dark),
                home: const Scaffold(body: Center(child: Text('Chat Root'))),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        navKey.currentState!.push(
          GrassBagAdaptivePageRoute<void>(
            builder: (_) => GrassBagGlassTierScope(
              tier: GrassBagGlassTier.frosted,
              child: SettingsPage(
                initialSection: SettingsSection.general,
                onOpenWebUi: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 1. Full-height flush sidebar: edge-to-edge top/left/bottom, 0 shadow, 0.5px right hairline!
        final sidebarFinder = find.byKey(const ValueKey('settings-flush-sidebar'));
        expect(sidebarFinder, findsOneWidget);
        final sidebarRect = tester.getRect(sidebarFinder);
        expect(sidebarRect.left, closeTo(0.0, 0.1));
        expect(sidebarRect.top, closeTo(0.0, 0.1));
        expect(sidebarRect.bottom, closeTo(834.0, 0.1));
        expect(sidebarRect.width, inInclusiveRange(280.0, 310.0));
        final sidebarDeco = tester.widget<DecoratedBox>(sidebarFinder).decoration as BoxDecoration;
        expect(sidebarDeco.boxShadow, isNull);
        expect(sidebarDeco.borderRadius, isNull);
        expect((sidebarDeco.border! as Border).right.width, closeTo(0.5, 1e-6));

        // 2. Top-left circular Liquid Glass Back button `<` present; weird "完成" & sidebar toggle GONE!
        final backBtnFinder = find.byKey(const ValueKey('settings-pad-back-btn'));
        expect(backBtnFinder, findsOneWidget);
        expect(find.byKey(const ValueKey('settings-pad-done-btn')), findsNothing);
        expect(find.text('完成'), findsNothing);
        expect(find.byKey(const ValueKey('settings-sidebar-toggle-btn')), findsNothing);
        expect(find.byKey(const ValueKey('settings-sidebar-expand-btn')), findsNothing);

        // 3. Top account row is NEVER clipped under header, ZERO plastic outer group cards
        final accountFinder = find.byKey(const ValueKey('settings-hero-account-row'));
        expect(accountFinder, findsOneWidget);
        expect(tester.getRect(accountFinder).top, greaterThan(sidebarRect.top + 80.0));
        expect(
          find.descendant(of: sidebarFinder, matching: find.byType(GrassBagGroupedSection)),
          findsNothing,
        );
        expect(
          find.descendant(of: sidebarFinder, matching: find.byType(GrassBagCard)),
          findsNothing,
        );

        // 4. Unified native Apple inner corner radius (13pt) & ZERO BoxShadow on selected row
        final searchSurface = tester.widget<GrassBagFresnelGlassSurface>(
          find.byKey(const ValueKey('settings-sidebar-search-surface')),
        );
        expect(searchSurface.borderRadius, closeTo(13.0, 1e-6));
        final selectedRail = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('settings-split-selected-rail')),
        );
        final selectedDeco = selectedRail.decoration! as ShapeDecoration;
        expect(selectedDeco.shadows, isNull);
        expect(
          (selectedDeco.shape as RoundedSuperellipseBorder).borderRadius,
          BorderRadius.circular(13.0),
        );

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

        // 6. Non-DSH kernel decoupling holds on Pad Split-View (zero DSH hardcoding!)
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

        // 7. Tapping top-left Back button pops Settings cleanly back to chat root!
        await tester.tap(backBtnFinder);
        await tester.pumpAndSettle();
        expect(find.text('Chat Root'), findsOneWidget);
        expect(sidebarFinder, findsNothing);
      },
    );

    testWidgets(
      'Tablet docked SessionsSidebar is full-height flush with ZERO 2x2 quick buttons while Phone drawer stays untouched',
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
                      width: 292,
                      height: 834,
                      child: SessionsSidebar(
                        isTabletDocked: true,
                        dockedWidth: 292,
                        reserveLeadingToggleSpace: true,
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

        // Full-height flush (0 outer margin, 0 shadow, 0.5px right hairline)
        final dockFinder = find.byKey(const ValueKey('sessions-flush-docked-sidebar'));
        expect(dockFinder, findsOneWidget);
        final dockRect = tester.getRect(dockFinder);
        expect(dockRect.left, closeTo(0.0, 0.1));
        expect(dockRect.top, closeTo(0.0, 0.1));
        expect(dockRect.bottom, closeTo(834.0, 0.1));
        final dockDeco = tester.widget<DecoratedBox>(dockFinder).decoration as BoxDecoration;
        expect(dockDeco.boxShadow, isNull);
        expect(dockDeco.borderRadius, isNull);
        expect((dockDeco.border! as Border).right.width, closeTo(0.5, 1e-6));

        // ZERO 2x2 quick-nav grid buttons & ZERO misplaced right-corner sidebar toggle!
        expect(find.byKey(const ValueKey('pad-sidebar-quick-nav')), findsNothing);
        expect(find.byKey(const ValueKey('pad-sidebar-nav-chat')), findsNothing);
        expect(find.byKey(const ValueKey('pad-sidebar-nav-workspace')), findsNothing);
        expect(find.byKey(const ValueKey('pad-sidebar-nav-miniapps')), findsNothing);
        expect(find.byKey(const ValueKey('pad-sidebar-nav-settings')), findsNothing);
        expect(
          find.descendant(of: dockFinder, matching: find.byIcon(CupertinoIcons.sidebar_left)),
          findsNothing,
        );

        // Phone drawer (isTabletDocked: false) remains 100% untouched (zero regression!)
        tester.view.physicalSize = const Size(390, 844);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MediaQuery(
              data: const MediaQueryData(
                size: Size(390, 844),
                viewPadding: EdgeInsets.only(top: 47, bottom: 34),
                platformBrightness: Brightness.dark,
              ),
              child: MaterialApp(
                theme: _buildTheme(Brightness.dark),
                home: GrassBagGlassTierScope(
                  tier: GrassBagGlassTier.frosted,
                  child: Scaffold(
                    body: SizedBox(
                      width: 320,
                      height: 844,
                      child: SessionsSidebar(
                        isTabletDocked: false,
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
        expect(find.byKey(const ValueKey('sessions-flush-docked-sidebar')), findsNothing);
        expect(find.byKey(const ValueKey('pad-sidebar-quick-nav')), findsNothing);
      },
    );

    testWidgets(
      'Pad GrassBagShell anchors sidebar.left symmetrically with sidebar.right at 0.0px drift across expand/collapse & Cmd+\\',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1194, 834);
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          tabletSidebarOpen: true,
          tabletWorkbenchOpen: false,
        );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MediaQuery(
              data: const MediaQueryData(
                size: Size(1194, 834),
                viewPadding: EdgeInsets.only(top: 24, bottom: 20),
                platformBrightness: Brightness.dark,
              ),
              child: MaterialApp(
                theme: _buildTheme(Brightness.dark),
                home: GrassBagGlassTierScope(
                  tier: GrassBagGlassTier.solid,
                  child: const GrassBagShell(),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // ZERO 2x2 quick-nav buttons & ZERO right-side toolbar clutter!
        expect(find.byKey(const ValueKey('pad-sidebar-quick-nav')), findsNothing);
        expect(find.byKey(const ValueKey('pad-toolbar-cmd-palette')), findsNothing);
        expect(find.byKey(const ValueKey('pad-toolbar-new-chat')), findsNothing);

        // Left `sidebar.left` and right `sidebar.right` are 100% pixel-symmetrical!
        final leftToggle = find.byKey(const ValueKey('top-left-true'));
        final rightToggle = find.byKey(const ValueKey('top-right-true'));
        expect(leftToggle, findsOneWidget);
        expect(rightToggle, findsOneWidget);
        final expandedLeftRect = tester.getRect(leftToggle);
        final expandedRightRect = tester.getRect(rightToggle);
        expect(expandedLeftRect.width, closeTo(44.0, 0.1));
        expect(expandedLeftRect.height, closeTo(44.0, 0.1));
        expect(expandedRightRect.width, closeTo(44.0, 0.1));
        expect(expandedRightRect.height, closeTo(44.0, 0.1));
        expect(expandedLeftRect.top, closeTo(expandedRightRect.top, 0.1));
        expect(expandedLeftRect.left, closeTo(1194.0 - expandedRightRect.right, 0.1));

        // Tap top-left `sidebar.left` to collapse -> button stays at EXACT SAME pixel (0.0px drift!)
        await tester.tap(leftToggle);
        await tester.pumpAndSettle();
        expect(container.read(appProvider).tabletSidebarOpen, isFalse);
        final collapsedLeftRect = tester.getRect(leftToggle);
        expect(collapsedLeftRect.left, closeTo(expandedLeftRect.left, 0.1));
        expect(collapsedLeftRect.top, closeTo(expandedLeftRect.top, 0.1));
        expect(collapsedLeftRect.width, closeTo(expandedLeftRect.width, 0.1));
        expect(collapsedLeftRect.height, closeTo(expandedLeftRect.height, 0.1));
        expect(find.byKey(const ValueKey('top-left-tab-new-chat')), findsOneWidget);

        // Toggle back open via Cmd+\ (meta + backslash) -> still 0.0px drift!
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.backslash);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.backslash);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pumpAndSettle();
        expect(container.read(appProvider).tabletSidebarOpen, isTrue);
        final reopenedLeftRect = tester.getRect(leftToggle);
        expect(reopenedLeftRect, expandedLeftRect);
      },
    );

    testWidgets(
      'Pad docked SessionsSidebar unifies concentric radii while Phone drawer preserves original radii',
      (tester) async {
        Future<void> verifyMode({
          required bool isTabletDocked,
          required Size viewport,
          required double expectedRowCardRadius,
          required double expectedRowClipRadius,
          required double expectedActionRadius,
          required double expectedHostCardRadius,
          required double expectedHostButtonRadius,
          required bool expectFooterPill,
          required double expectedFooterSurfaceRadius,
          required double? expectedFooterTapRadius,
          String? hostCardKey,
          String? hostButtonKey,
        }) async {
          tester.view.devicePixelRatio = 1.0;
          tester.view.physicalSize = viewport;
          final container = ProviderContainer();
          addTearDown(container.dispose);
          final ctrl = container.read(appProvider.notifier);
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          ctrl.state = ctrl.state.copyWith(
            isDark: true,
            glassTier: GrassBagGlassTier.frosted,
            sessions: [
              ChatSessionItem(
                id: 's1',
                title: '同心圆角校验会话',
                group: '今天',
                workspaceName: 'grassbag',
                updatedAt: nowMs - 60000,
              ),
            ],
            activeSessionId: 's1',
          );

          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MediaQuery(
                data: MediaQueryData(
                  size: viewport,
                  viewPadding: isTabletDocked
                      ? const EdgeInsets.only(top: 24, bottom: 20)
                      : const EdgeInsets.only(top: 47, bottom: 34),
                  platformBrightness: Brightness.dark,
                ),
                child: MaterialApp(
                  theme: _buildTheme(Brightness.dark),
                  home: GrassBagGlassTierScope(
                    tier: GrassBagGlassTier.frosted,
                    child: Scaffold(
                      body: SizedBox(
                        width: isTabletDocked ? 292 : 332,
                        height: viewport.height,
                        child: SessionsSidebar(
                          isTabletDocked: isTabletDocked,
                          dockedWidth: 292,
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

          // 0. Outer container / search bar check
          if (!isTabletDocked) {
            final liveOuterClips = tester
                .widgetList<ClipRSuperellipse>(find.byType(ClipRSuperellipse))
                .where((w) => w.borderRadius == BorderRadius.circular(28.0));
            final kyantOuterGlasses = tester
                .widgetList<GrassBagGlass>(find.byType(GrassBagGlass))
                .where((w) => (w.borderRadius - 28.0).abs() < 1e-6);
            expect(liveOuterClips.isNotEmpty || kyantOuterGlasses.isNotEmpty, isTrue);
          } else {
            final searchSurface = tester.widget<GrassBagFresnelGlassSurface>(
              find.byKey(const ValueKey('pad-sidebar-search-surface')),
            );
            expect(searchSurface.borderRadius, closeTo(expectedRowCardRadius, 1e-6));
          }

          // 1. Session row card, long-press anticipation, and outer ClipRSuperellipse
          final rowFinder = find.byKey(const ValueKey('row-s1'));
          expect(rowFinder, findsOneWidget);
          final rowClip = tester.widget<ClipRSuperellipse>(
            find.descendant(of: rowFinder, matching: find.byType(ClipRSuperellipse)).first,
          );
          expect(rowClip.borderRadius, BorderRadius.circular(expectedRowClipRadius));

          final rowCard = tester.widget<AnimatedContainer>(
            find.descendant(of: rowFinder, matching: find.byType(AnimatedContainer)).first,
          );
          final rowDeco = rowCard.decoration! as ShapeDecoration;
          expect(
            (rowDeco.shape as RoundedSuperellipseBorder).borderRadius,
            BorderRadius.circular(expectedRowCardRadius),
          );

          final trigger = tester.widget<GrassBagGlassLongPressTrigger>(
            find.descendant(
              of: rowFinder,
              matching: find.byType(GrassBagGlassLongPressTrigger),
            ),
          );
          expect(trigger.anticipationBorderRadius, closeTo(expectedRowClipRadius, 1e-6));

          // 2. Swipe left to reveal archive & delete capsules
          await tester.timedDrag(
            rowFinder,
            const Offset(-140, 0),
            const Duration(milliseconds: 240),
          );
          await tester.pumpAndSettle();
          final archiveBox = tester.widget<DecoratedBox>(
            find.descendant(
              of: find.byKey(const ValueKey('swipe-archive-s1')),
              matching: find.byType(DecoratedBox),
            ),
          );
          expect(
            ((archiveBox.decoration as ShapeDecoration).shape as RoundedSuperellipseBorder)
                .borderRadius,
            BorderRadius.circular(expectedActionRadius),
          );
          final deleteBox = tester.widget<DecoratedBox>(
            find.descendant(
              of: find.byKey(const ValueKey('swipe-delete-s1')),
              matching: find.byType(DecoratedBox),
            ),
          );
          expect(
            ((deleteBox.decoration as ShapeDecoration).shape as RoundedSuperellipseBorder)
                .borderRadius,
            BorderRadius.circular(expectedActionRadius),
          );
          if (isTabletDocked) {
            expect(expectedActionRadius, lessThan(expectedRowCardRadius));
          }

          // Verify swipe backing matches rowClipRadius
          final swipingBackingFound = tester
              .widgetList<DecoratedBox>(
                find.descendant(of: rowFinder, matching: find.byType(DecoratedBox)),
              )
              .any((box) {
                final deco = box.decoration;
                if (deco is! ShapeDecoration || deco.shadows == null || deco.shadows!.isEmpty) {
                  return false;
                }
                final shape = deco.shape;
                return shape is RoundedSuperellipseBorder &&
                    shape.borderRadius == BorderRadius.circular(expectedRowClipRadius);
              });
          expect(swipingBackingFound, isTrue);

          // Close left tray via right drag so footer checks run on settled state
          await tester.timedDrag(
            rowFinder,
            const Offset(160, 0),
            const Duration(milliseconds: 220),
          );
          await tester.pumpAndSettle();

          // 3. Footer host card & nested host button radii
          final hostCardFinder = hostCardKey != null
              ? find.byKey(ValueKey(hostCardKey))
              : find
                  .ancestor(
                    of: find.byKey(const ValueKey('drawer-host-name')),
                    matching: find.byType(GrassBagFresnelGlassSurface),
                  )
                  .first;
          final hostCard = tester.widget<GrassBagFresnelGlassSurface>(hostCardFinder);
          expect(hostCard.borderRadius, closeTo(expectedHostCardRadius, 1e-6));

          final hostButtonFinder = hostButtonKey != null
              ? find.byKey(ValueKey(hostButtonKey))
              : find
                  .ancestor(
                    of: find.byKey(const ValueKey('drawer-host-name')),
                    matching: find.byType(GrassBagSpringTap),
                  )
                  .first;
          final hostButton = tester.widget<GrassBagSpringTap>(hostButtonFinder);
          expect(hostButton.borderRadius, closeTo(expectedHostButtonRadius, 1e-6));

          // 4. Footer labeled buttons (功能 / 设置)
          for (final tooltip in const ['全部功能', '设置']) {
            final tooltipFinder = find.byTooltip(tooltip);
            expect(tooltipFinder, findsOneWidget);
            final tap = tester.widget<GrassBagSpringTap>(
              find.descendant(of: tooltipFinder, matching: find.byType(GrassBagSpringTap)),
            );
            expect(tap.borderRadius, expectedFooterTapRadius);
            final surface = tester.widget<GrassBagFresnelGlassSurface>(
              find.descendant(
                of: tooltipFinder,
                matching: find.byType(GrassBagFresnelGlassSurface),
              ),
            );
            expect(surface.isPill, expectFooterPill);
            expect(surface.borderRadius, closeTo(expectedFooterSurfaceRadius, 1e-6));
          }
        }

        addTearDown(tester.view.reset);

        await verifyMode(
          isTabletDocked: true,
          viewport: const Size(1194, 834),
          expectedRowCardRadius: GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius,
          expectedRowClipRadius: GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius,
          expectedActionRadius: GrassBagPageTransitionsBuilder.concentricRadius(
            GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius,
            2.0,
          ),
          expectedHostCardRadius: GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius,
          expectedHostButtonRadius: GrassBagPageTransitionsBuilder.concentricRadius(
            GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius,
            6.0,
          ),
          expectFooterPill: false,
          expectedFooterSurfaceRadius: GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius,
          expectedFooterTapRadius: GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius,
          hostCardKey: 'pad-sidebar-host-card',
          hostButtonKey: 'pad-sidebar-host-button',
        );

        await verifyMode(
          isTabletDocked: false,
          viewport: const Size(390, 844),
          expectedRowCardRadius: 14.0,
          expectedRowClipRadius: 18.0,
          expectedActionRadius: 15.0,
          expectedHostCardRadius: 18.0,
          expectedHostButtonRadius: 16.0,
          expectFooterPill: true,
          expectedFooterSurfaceRadius: 18.0,
          expectedFooterTapRadius: 999.0,
        );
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

    // 0. Real GrassBagShell Pad Workspace Dark & Light (Apple iPadOS NavigationSplitView + Floating Toolbar)
    ProviderContainer makeWorkspaceContainer({required bool isDark}) {
      final c = ProviderContainer();
      final ctrl = c.read(appProvider.notifier);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final local = ctrl.state.localHost.copyWith(
        online: true,
        bridged: true,
        dshVersion: '0.3.2',
      );
      ctrl.state = ctrl.state.copyWith(
        isDark: isDark,
        glassTier: GrassBagGlassTier.liquid,
        tabletSidebarOpen: true,
        tabletWorkbenchOpen: false,
        hosts: [local],
        activeHostId: local.id,
        connectionPhase: ConnectionPhase.connected,
        sessions: [
          ChatSessionItem(
            id: 's1',
            title: 'iPadOS 27 液态玻璃交互评审',
            group: '置顶',
            workspaceName: 'grassbag',
            updatedAt: nowMs - 120000,
            pinned: true,
            running: true,
          ),
          ChatSessionItem(
            id: 's2',
            title: '服务端流式渲染性能调优',
            group: '今天',
            workspaceName: 'grassbag',
            updatedAt: nowMs - 900000,
          ),
          ChatSessionItem(
            id: 's3',
            title: '小程序沙箱安全审计清单',
            group: '今天',
            workspaceName: 'miniapps',
            updatedAt: nowMs - 3600000,
          ),
          ChatSessionItem(
            id: 's4',
            title: '远程主机 SSH 隧道自动重连方案',
            group: '昨天',
            workspaceName: 'infra',
            updatedAt: nowMs - 86400000,
          ),
        ],
        activeSessionId: 's1',
        turns: const [
          NormalizedTurn(
            turnId: 'turn-1',
            stableKey: 'turn-1',
            status: 'completed',
            userMessage: NormalizedUserMessage(
              id: 'u-1',
              text: '请按照 Apple iPadOS 官方 HIG 规范，完成 Pad v4 全高贴边无边框分栏与对称控件深度适配。',
            ),
            assistantText:
                '已完成 Pad v4 Apple iPadOS 原生深度适配：\n\n'
                '1. **纯正全高贴边无边框分栏（Flush Edge-to-Edge）**：取消外框与外阴影，仅以 `0.5px` 极细垂直分割线干净分隔，移除四宫格大按钮，与手机版保持高度一致的熟悉心智。\n'
                '2. **严格左右对称的固定锚定开关**：左上角 `sidebar.left` 永远固定在屏幕左上角同一坐标，与右上角 `sidebar.right` 保持 44×44 圆形液态玻璃像素级镜像对称。\n'
                '3. **全链路去脏阴影 & 设置页标准返回**：设置页左上角配备标准圆形液态玻璃返回键 `<` 并移除怪异「完成」键；弹层与转场全面清零厚重发灰阴影。',
          ),
        ],
      );
      return c;
    }

    final wsDarkContainer = makeWorkspaceContainer(isDark: true);
    addTearDown(wsDarkContainer.dispose);
    final wsDarkKey = GlobalKey();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: wsDarkContainer,
        child: RepaintBoundary(
          key: wsDarkKey,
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
                child: const GrassBagShell(),
              ),
            ),
          ),
        ),
      ),
    );
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, wsDarkKey, '$captureDir/workspace_dark_v4.png');

    // Also capture dark collapsed sidebar state to prove 0.0px button anchor & symmetry!
    wsDarkContainer.read(appProvider.notifier).setTabletSidebarOpen(false);
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, wsDarkKey, '$captureDir/workspace_dark_collapsed_v4.png');

    await clearScene();
    final wsLightContainer = makeWorkspaceContainer(isDark: false);
    addTearDown(wsLightContainer.dispose);
    final wsLightKey = GlobalKey();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: wsLightContainer,
        child: RepaintBoundary(
          key: wsLightKey,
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
                child: const GrassBagShell(),
              ),
            ),
          ),
        ),
      ),
    );
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, wsLightKey, '$captureDir/workspace_light_v4.png');

    // Also capture collapsed sidebar state to prove 0.0px button anchor & symmetry!
    wsLightContainer.read(appProvider.notifier).setTabletSidebarOpen(false);
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, wsLightKey, '$captureDir/workspace_light_collapsed_v4.png');

    await clearScene();
    // 1. AFTER Settings Split-View Dark (1194x834 @2x, Full-height flush + top-left Back `<` + NO Done)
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
    await _captureBoundaryPng(tester, darkKey, '$captureDir/settings_dark_v4.png');

    // 2. AFTER Settings Split-View Light (1194x834 @2x, Full-height flush + top-left Back `<` + NO Done)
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
    await _captureBoundaryPng(tester, lightKey, '$captureDir/settings_light_v4.png');

    // 3. AFTER Pad Page Push Transition Mid-Frame Dark (0.97 receding base + zero muddy left shadow strip!)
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
    await _captureBoundaryPng(tester, transKey, '$captureDir/transition_after_dark_v4.png');

    // 4. AFTER Pad Page Sheet (820pt wide + clean whisper-light halo) Light
    await clearScene();
    final pageSheetNavKey = GlobalKey<NavigatorState>();
    final pageSheetKey = GlobalKey();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: lightContainer,
        child: RepaintBoundary(
          key: pageSheetKey,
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
              navigatorKey: pageSheetNavKey,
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
      pageSheetNavKey.currentContext!,
      title: '连接主机与快速配置',
      sheetStyle: GrassBagPadSheetStyle.pageSheet,
      glassTier: GrassBagGlassTier.liquid,
      builder: _buildPadSheetDemoBody,
    );
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, pageSheetKey, '$captureDir/page_sheet_light_v4.png');

    // 5. AFTER Pad Centered Form Sheet Dark (0 drop shadow + crisp 0.5px optical rim)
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
      sheetStyle: GrassBagPadSheetStyle.formSheet,
      maxWidth: 580,
      glassTier: GrassBagGlassTier.liquid,
      builder: _buildPadSheetDemoBody,
    );
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, sheetDarkKey, '$captureDir/form_sheet_dark_v4.png');

    // 6. AFTER Pad Centered Form Sheet Light (whisper-light black@0.065 halo)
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
      sheetStyle: GrassBagPadSheetStyle.formSheet,
      maxWidth: 580,
      glassTier: GrassBagGlassTier.liquid,
      builder: _buildPadSheetDemoBody,
    );
    await settleOpticalGlass();
    await _captureBoundaryPng(tester, sheetLightKey, '$captureDir/form_sheet_light_v4.png');
    await clearScene();
  });
}
