import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui_adapter/mini_app_launch_route.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

String? _findCupertinoIconsFontPath() {
  final home = Platform.environment['HOME'] ?? '';
  final direct =
      '$home/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf';
  if (File(direct).existsSync()) return direct;
  final pubCacheDir = Directory('$home/.pub-cache/hosted/pub.dev');
  if (pubCacheDir.existsSync()) {
    for (final entry in pubCacheDir.listSync()) {
      if (entry is Directory && entry.path.contains('cupertino_icons-')) {
        final candidate = '${entry.path}/assets/CupertinoIcons.ttf';
        if (File(candidate).existsSync()) return candidate;
      }
    }
  }
  return null;
}

Future<void> _loadRealFontsForScreenshots() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;
  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        final bytes = await f.readAsBytes();
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
        added = true;
      }
    }
    if (added) await loader.load();
  }

  const cjkFallback = [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ];
  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', cjkFallback);
  await tryLoad('Hiragino Sans GB', cjkFallback);
  await tryLoad('Songti SC', [
    '/System/Library/Fonts/Supplemental/Songti.ttc',
    ...cjkFallback,
  ]);
  await tryLoad('ArialUnicode', [
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('FlutterTest', cjkFallback);
  await tryLoad('Roboto', cjkFallback);
  await tryLoad('Georgia', [
    '/System/Library/Fonts/Supplemental/Georgia.ttf',
    ...cjkFallback,
  ]);
  await tryLoad('SF Pro Rounded', [
    '/System/Library/Fonts/SFNSRounded.ttf',
    ...cjkFallback,
  ]);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    ...cjkFallback,
  ]);
  await tryLoad('monospace', [
    '/System/Library/Fonts/SFNSMono.ttf',
    ...cjkFallback,
  ]);
  final cupertinoPath = _findCupertinoIconsFontPath();
  if (cupertinoPath != null) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoPath]);
  }
}

Future<void> _maybeSaveScreenshot(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String filename,
) async {
  final dir = Platform.environment['GB_SCREENSHOT_DIR'];
  if (dir == null || dir.trim().isEmpty) return;
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final outDir = Directory(dir);
    if (!outDir.existsSync()) outDir.createSync(recursive: true);
    final file = File('${outDir.path}/$filename');
    await file.writeAsBytes(data.buffer.asUint8List());
  });
}

Widget _wrapHostApp(
  Widget child, {
  Brightness brightness = Brightness.light,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
  bool highContrast = false,
  bool disableAnimations = false,
  GlobalKey? boundaryKey,
}) {
  final captureRealFonts =
      (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty;
  final baseTheme =
      GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  final theme = captureRealFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
          primaryTextTheme: baseTheme.primaryTextTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
        )
      : baseTheme;

  Widget app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (ctx, inner) {
      final mq = MediaQuery.of(ctx).copyWith(
        highContrast: highContrast,
        disableAnimations: disableAnimations,
      );
      Widget body = MediaQuery(
        data: mq,
        child: GrassBagGlassTierScope(
          tier: tier,
          child: GlassAccessibilityScope(
            child: GrassBagGlobalToastHost(
              child: inner ?? const SizedBox.shrink(),
            ),
          ),
        ),
      );
      if (captureRealFonts) {
        body = DefaultTextStyle.merge(
          style: const TextStyle(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: ['SFPro', 'ArialUnicode'],
          ),
          child: body,
        );
      }
      return body;
    },
    home: child,
  );

  if (boundaryKey != null) {
    app = RepaintBoundary(key: boundaryKey, child: app);
  }

  return ProviderScope(
    overrides: [
      appProvider.overrideWith((ref) {
        final ctrl = GrassBagController();
        ctrl.setGlassTier(tier);
        return ctrl;
      }),
    ],
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: app,
    ),
  );
}

void main() {
  setUp(() async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GbMiniAppRegistry.instance.resetForTest();
    MiniAppAppearanceStore.instance.resetForTest();
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  group('MiniAppThemeScope integration, neutral Apple canvas & TSX useTheme()', () {
    testWidgets(
      'mounts MiniAppThemeScope from package.accent and package.theme, keeps neutral canvas, and streams live values to TSX useTheme()',
      (tester) async {
        const tsx = r'''
import { Navigation, VStack, Text, useTheme, useReducedMotion } from "scripting";

function Probe() {
  const theme = useTheme();
  const reduced = useReducedMotion();
  return (
    <VStack spacing={8}>
      <Text>{`preset:${theme.preset}|surface:${theme.surfaceStyle}|dark:${theme.isDark}`}</Text>
      <Text>{`primary:${theme.colors.primary}|reduced:${reduced}`}</Text>
    </VStack>
  );
}

Navigation.present(<Probe />);
''';

        // 1. package.accent = 'emerald' -> liquidGlass with Apple HIG Emerald accent & pure neutral surface
        final emeraldPkg = GbMiniAppPackage(
          id: 'm2c-emerald-accent',
          name: '翡翠预算本',
          subtitle: 'Accent inheritance check',
          icon: 'leaf.fill',
          accent: 'emerald',
          initialPage: 'home',
          pages: const {},
          runtimeKind: GbMiniAppRuntimeKind.scripting,
          entryFile: 'index.tsx',
          files: const {'index.tsx': tsx},
        );

        await tester.pumpWidget(
          _wrapHostApp(
            GbMiniAppHostRunner(package: emeraldPkg),
            brightness: Brightness.dark,
            disableAnimations: true,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(tester.takeException(), isNull);
        expect(find.text('preset:liquidGlass|surface:liquidGlass|dark:true'), findsOneWidget);
        expect(find.text('primary:#30C48D|reduced:true'), findsOneWidget);

        final probeCtx = tester.element(
          find.text('preset:liquidGlass|surface:liquidGlass|dark:true'),
        );
        final scopedTheme = MiniAppThemeScope.of(probeCtx);
        expect(scopedTheme.preset, MiniAppThemePreset.liquidGlass);
        expect(scopedTheme.colors.primary, const Color(0xFF30C48D));
        // Dark canvas & neutral cards stay strictly pure neutral midnight (never muddy green!)
        expect(scopedTheme.colors.background, const Color(0xFF0E1117));
        expect(scopedTheme.colors.surfaceSolid, const Color(0xFF1B1F28));
        expect(GrassBagTokens.of(probeCtx).primary, const Color(0xFF30C48D));

        // 2. package.theme = editorial with indigo accent -> editorial solid surface + Georgia family
        final editorialPkg = GbMiniAppPackage(
          id: 'm2c-editorial-theme',
          name: '晨读杂志',
          subtitle: 'Editorial theme check',
          icon: 'book.fill',
          accent: 'indigo',
          theme: const MiniAppThemeConfig(
            preset: MiniAppThemePreset.editorial,
            accentColor: 'indigo',
          ),
          initialPage: 'home',
          pages: const {},
          runtimeKind: GbMiniAppRuntimeKind.scripting,
          entryFile: 'index.tsx',
          files: const {'index.tsx': tsx},
        );

        await tester.pumpWidget(
          _wrapHostApp(
            GbMiniAppHostRunner(package: editorialPkg),
            brightness: Brightness.light,
            disableAnimations: false,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(tester.takeException(), isNull);
        expect(find.text('preset:editorial|surface:solid|dark:false'), findsOneWidget);
        expect(find.text('primary:#4F5BD5|reduced:false'), findsOneWidget);

        final edCtx = tester.element(
          find.text('preset:editorial|surface:solid|dark:false'),
        );
        final edTheme = MiniAppThemeScope.of(edCtx);
        expect(edTheme.preset, MiniAppThemePreset.editorial);
        expect(edTheme.fontFamily, MiniAppFontFamily.editorial);
      },
    );
  });

  group('MiniAppAppearanceSheet & per-app persistence + allowUserOverride/highContrast guardrails', () {
    testWidgets(
      'switches preset, dark mode, and accent live, persists per appId without mutating package, and resets cleanly',
      (tester) async {
        const tsx = r'''
import { Navigation, VStack, Text, useTheme } from "scripting";
function View() {
  const t = useTheme();
  return <VStack><Text>{`${t.preset}|${t.isDark}|${t.colors.primary}`}</Text></VStack>;
}
Navigation.present(<View />);
''';

        final pkg = GbMiniAppPackage(
          id: 'm2c-appearance-app',
          name: '清单工坊',
          subtitle: 'User override check',
          icon: 'checklist',
          accent: 'teal',
          initialPage: 'home',
          pages: const {},
          runtimeKind: GbMiniAppRuntimeKind.scripting,
          entryFile: 'index.tsx',
          files: const {'index.tsx': tsx},
        );

        await tester.pumpWidget(
          _wrapHostApp(
            Column(
              children: [
                Expanded(child: GbMiniAppHostRunner(package: pkg)),
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: MiniAppAppearanceSheet(package: pkg),
                ),
              ],
            ),
            brightness: Brightness.light,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        // Initial: liquidGlass light teal (Apple HIG #147EC2)
        expect(find.text('liquidGlass|false|#147EC2'), findsOneWidget);

        // Switch appearance mode to 深色
        await tester.tap(find.text('深色'));
        await tester.pumpAndSettle();

        // Switch preset to 暖纸杂志 (editorial)
        await tester.tap(find.byKey(const ValueKey('mini_app_preset_editorial')));
        await tester.pumpAndSettle();

        // Switch accent to 珊瑚 (coral, Apple HIG #FF7A68 in dark)
        await tester.tap(find.byKey(const ValueKey('mini_app_accent_coral')));
        await tester.pumpAndSettle();

        // Immediate reactive update in TSX useTheme() with zero white screen!
        expect(find.text('editorial|true|#FF7A68'), findsOneWidget);

        // Package itself is completely unmutated!
        expect(pkg.accent, 'teal');
        expect(pkg.theme, isNull);

        // Persisted per appId in SharedPreferences!
        final freshStore = MiniAppAppearanceStore();
        await freshStore.hydrate();
        final saved = freshStore.overrideFor(pkg.id);
        expect(saved.colorScheme, MiniAppColorSchemePreference.dark);
        expect(saved.preset, MiniAppThemePreset.editorial);
        expect(saved.accentColor, 'coral');
        expect(freshStore.overrideFor('other-app').isEmpty, isTrue);

        // One-tap reset restores app default immediately!
        await tester.tap(find.byKey(const ValueKey('mini_app_appearance_reset_btn')));
        await tester.pumpAndSettle();
        expect(find.text('liquidGlass|false|#147EC2'), findsOneWidget);
        expect(MiniAppAppearanceStore.instance.overrideFor(pkg.id).isEmpty, isTrue);
      },
    );

    testWidgets(
      'respects allowUserOverride == false lock while enforcing system highContrast solid accessibility',
      (tester) async {
        final lockedPkg = GbMiniAppPackage(
          id: 'm2c-locked-brand-app',
          name: '品牌专享杂志',
          subtitle: 'Locked visual identity',
          icon: 'lock.fill',
          accent: 'coral',
          theme: const MiniAppThemeConfig(
            preset: MiniAppThemePreset.editorial,
            allowUserOverride: false,
          ),
          initialPage: 'home',
          pages: const {
            'home': GbMiniAppPageSpec(
              id: 'home',
              title: '首页',
              body: <String, dynamic>{'type': 'text', 'text': '锁定主题测试'},
            ),
          },
        );

        await MiniAppAppearanceStore.instance.setOverride(
          lockedPkg.id,
          const MiniAppUserThemeOverride(
            preset: MiniAppThemePreset.minimalFlat,
            colorScheme: MiniAppColorSchemePreference.dark,
            accentColor: 'emerald',
          ),
        );

        await tester.pumpWidget(
          _wrapHostApp(
            Column(
              children: [
                Expanded(child: GbMiniAppHostRunner(package: lockedPkg)),
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: MiniAppAppearanceSheet(package: lockedPkg),
                ),
              ],
            ),
            brightness: Brightness.light,
            highContrast: true,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        expect(find.text('该应用已锁定专属视觉风格'), findsOneWidget);
        expect(find.byKey(const ValueKey('mini_app_appearance_a11y_badge')), findsOneWidget);
        expect(find.text('系统高对比度已生效'), findsOneWidget);

        final bodyCtx = tester.element(find.text('锁定主题测试'));
        final resolved = MiniAppThemeScope.of(bodyCtx);
        expect(resolved.preset, MiniAppThemePreset.editorial);
        expect(resolved.isDark, isFalse);
        expect(resolved.highContrast, isTrue);
        expect(resolved.surfaceStyle, MiniAppSurfaceStyle.solid);
        expect(resolved.glassTier, GrassBagGlassTier.solid);
      },
    );
  });

  group('MiniAppFloatingCapsule, dockedInNavBar, idle dimming & zero InkWell', () {
    testWidgets(
      'uses zero InkWell, supports dockedInNavBar without obstacle scan, dims after 3s idle, and disposes with zero pending timers',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        var menuCount = 0;
        var closeCount = 0;
        final overlayKey = GlobalKey<GbMiniAppFloatingOverlayState>();

        await tester.pumpWidget(
          _wrapHostApp(
            Scaffold(
              body: GbMiniAppFloatingOverlay(
                key: overlayKey,
                idleDimming: true,
                idleDimDelay: const Duration(seconds: 3),
                onOpenMenu: () => menuCount++,
                onBackOrClose: () => closeCount++,
                child: const Center(child: Text('内容画布')),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          find.descendant(
            of: find.byType(MiniAppFloatingCapsule),
            matching: find.byType(InkWell),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(MiniAppFloatingCapsule),
            matching: find.byType(GrassBagSpringTap),
          ),
          findsNWidgets(2),
        );
        expect(
          find.descendant(
            of: find.byType(MiniAppFloatingCapsule),
            matching: find.byType(GrassBagGlass),
          ),
          findsOneWidget,
        );

        expect(overlayKey.currentState!.isDimmed, isFalse);
        await tester.pump(const Duration(seconds: 3, milliseconds: 50));
        expect(overlayKey.currentState!.isDimmed, isTrue);

        await tester.tap(find.byIcon(CupertinoIcons.ellipsis));
        await tester.pump(const Duration(milliseconds: 50));
        expect(menuCount, 1);
        expect(overlayKey.currentState!.isDimmed, isFalse);

        await tester.tap(find.byIcon(CupertinoIcons.xmark));
        await tester.pump(const Duration(milliseconds: 50));
        expect(closeCount, 1);

        await tester.pumpWidget(
          _wrapHostApp(
            Scaffold(
              body: GbMiniAppFloatingOverlay(
                key: overlayKey,
                dockedInNavBar: true,
                onOpenMenu: () => menuCount++,
                onBackOrClose: () => closeCount++,
                child: const Align(
                  alignment: Alignment.topRight,
                  child: GbMiniAppAvoidanceRegion(
                    weight: 4.0,
                    child: SizedBox(width: 80, height: 40, child: Text('顶栏按钮')),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));

        final dockedRect =
            tester.getRect(find.byKey(const ValueKey('mini_app_top_right_capsule')));
        expect(dockedRect.width, closeTo(66.0, 0.1));
        expect(dockedRect.height, closeTo(30.0, 0.1));
        expect(overlayKey.currentState!.activeTopAvoidanceInset, 0.0);
        expect(overlayKey.currentState!.isDimmed, isFalse);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'degrades cleanly to solid/outlined capsule with zero BackdropFilter under minimalFlat & highContrast',
      (tester) async {
        final flatTheme = MiniAppThemeResolver.resolve(
          config: const MiniAppThemeConfig(preset: MiniAppThemePreset.minimalFlat),
          hostBrightness: Brightness.light,
        );

        await tester.pumpWidget(
          _wrapHostApp(
            MiniAppThemeScope(
              theme: flatTheme,
              child: Center(
                child: SizedBox(
                  width: 76,
                  height: 32,
                  child: MiniAppFloatingCapsule(
                    onOpenMenu: () {},
                    onBackOrClose: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Layer-2 floating chrome stays real hardware Liquid Glass even on minimalFlat content!
        expect(
          find.descendant(
            of: find.byType(MiniAppFloatingCapsule),
            matching: find.byType(GrassBagGlass),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(MiniAppFloatingCapsule),
            matching: find.byType(InkWell),
          ),
          findsNothing,
        );

        // Under highContrast / solid tier, degrades cleanly to solid/outlined with zero BackdropFilter.
        final highContrastTheme = MiniAppThemeResolver.resolve(
          config: const MiniAppThemeConfig(preset: MiniAppThemePreset.minimalFlat),
          hostBrightness: Brightness.light,
          highContrast: true,
        );
        await tester.pumpWidget(
          _wrapHostApp(
            MiniAppThemeScope(
              theme: highContrastTheme,
              child: Center(
                child: SizedBox(
                  width: 76,
                  height: 32,
                  child: MiniAppFloatingCapsule(
                    onOpenMenu: () {},
                    onBackOrClose: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          find.descendant(
            of: find.byType(MiniAppFloatingCapsule),
            matching: find.byType(BackdropFilter),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(MiniAppFloatingCapsule),
            matching: find.byType(GrassBagGlass),
          ),
          findsNothing,
        );
      },
    );
  });

  group('GrassBagMiniAppRoute, CupertinoActivityIndicator loading & LayoutOverflowCapture', () {
    testWidgets(
      'GrassBagMiniAppRoute pushes and pops smoothly in normal and disableAnimations modes',
      (tester) async {
        final navKey = GlobalKey<NavigatorState>();

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navKey,
            home: const Scaffold(body: Center(child: Text('宿主首页'))),
          ),
        );

        unawaited(
          navKey.currentState!.push<void>(
            GrassBagMiniAppRoute<void>(
              builder: (_) => const Scaffold(body: Center(child: Text('独立小程序页'))),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));
        expect(find.text('独立小程序页'), findsOneWidget);
        expect(find.byType(Transform), findsWidgets);

        await tester.pumpAndSettle();
        expect(find.text('独立小程序页'), findsOneWidget);

        navKey.currentState!.pop();
        await tester.pumpAndSettle();
        expect(find.text('独立小程序页'), findsNothing);
        expect(find.text('宿主首页'), findsOneWidget);

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: MaterialApp(
              navigatorKey: navKey,
              home: const Scaffold(body: Center(child: Text('宿主首页'))),
            ),
          ),
        );
        unawaited(
          navKey.currentState!.push<void>(
            GrassBagMiniAppRoute<void>(
              builder: (_) => const Scaffold(body: Center(child: Text('无障碍淡入页'))),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));
        expect(find.text('无障碍淡入页'), findsOneWidget);
        await tester.pumpAndSettle();

        navKey.currentState!.pop();
        await tester.pumpAndSettle();
        expect(find.text('无障碍淡入页'), findsNothing);
      },
    );

    testWidgets(
      'loading state uses CupertinoActivityIndicator with zero CircularProgressIndicator',
      (tester) async {
        final pkg = GbMiniAppPackage(
          id: 'm2c-loading-check',
          name: '待水合应用',
          subtitle: 'Loading check',
          icon: 'sparkles',
          accent: 'teal',
          initialPage: 'home',
          pages: const {
            'home': GbMiniAppPageSpec(
              id: 'home',
              title: '首页',
              body: <String, dynamic>{'type': 'text', 'text': '已加载'},
            ),
          },
        );
        await GbMiniAppRegistry.instance.upsertCustomApp(pkg);
        final installed = GbMiniAppRegistry.instance.findById(pkg.id)!;

        await tester.pumpWidget(
          _wrapHostApp(GbMiniAppHostRunner(package: installed)),
        );
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
        await tester.pumpAndSettle();
        expect(find.byType(CircularProgressIndicator), findsNothing);
      },
    );

    test('LayoutOverflowCapture records up to 20 overflow warnings and restores FlutterError.onError', () {
      final originalHandler = FlutterError.onError;
      var forwardedCount = 0;
      FlutterError.onError = (_) => forwardedCount++;

      final capture = LayoutOverflowCapture(maxEntries: 20);
      capture.attach();
      expect(capture.isAttached, isTrue);

      FlutterError.reportError(
        FlutterErrorDetails(
          exception: StateError('ordinary error'),
          library: 'widgets library',
        ),
      );
      expect(capture.count, 0);
      expect(forwardedCount, 1);

      for (var i = 0; i < 25; i++) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: FlutterError('A RenderFlex overflowed by ${i + 1}.0 pixels on the right.'),
            library: 'rendering library',
          ),
        );
      }
      expect(capture.count, 20);
      expect(capture.hasOverflows, isTrue);
      expect(forwardedCount, 26);
      expect(capture.entries.first.message, contains('1.0 pixels'));

      capture.dispose();
      expect(capture.isAttached, isFalse);
      expect(capture.count, 0);
      FlutterError.onError = originalHandler;
    });
  });

  group('M2-C v2 2x Apple iOS 27 Real-World Comparisons', () {
    testWidgets(
      'renders v2 dark comparison: legacy dead-black + WeChat pill vs pure neutral midnight + sleek 30pt glass circles + restrained emerald accents',
      (tester) async {
        const size = Size(840, 948);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final boundaryKey = GlobalKey();
        final emeraldDark = refineMiniAppShellTheme(
          MiniAppThemeResolver.resolve(
            config: const MiniAppThemeConfig(
              preset: MiniAppThemePreset.liquidGlass,
              colorScheme: MiniAppColorSchemePreference.dark,
              accentColor: 'emerald',
            ),
            hostBrightness: Brightness.dark,
            hostGlassTier: GrassBagGlassTier.liquid,
          ),
          accentKey: 'emerald',
        );

        await tester.pumpWidget(
          _wrapHostApp(
            _ComparisonStage(
              title: 'M2-C v2 深色对比：纯粹中性午夜画布 + 融入液态圆钮 + 克制通透翡翠点缀',
              isDark: true,
              beforeLabel: 'BEFORE · 旧版死黑 + 硬灰外挂胶囊',
              afterLabel: 'AFTER · 纯净午夜 + 30pt 融入圆钮 + 克制翡翠点缀',
              beforePhone: _buildLegacyDarkBeforePhone(),
              afterPhone: _buildModernDarkAfterPhone(emeraldDark),
            ),
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            boundaryKey: boundaryKey,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 160));

        expect(tester.takeException(), isNull);
        expect(find.byType(MiniAppFloatingCapsule), findsOneWidget);
        await _maybeSaveScreenshot(
          tester,
          boundaryKey,
          'm2c-v2-compare-capsule-and-canvas-dark.png',
        );
      },
    );

    testWidgets(
      'renders v2 light comparison: airy frosted quick menu vs standalone Apple Appearance sheet with crisp HIG swatches',
      (tester) async {
        const size = Size(840, 948);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final boundaryKey = GlobalKey();
        final pkg = GbMiniAppPackage(
          id: 'm2c-v2-light-showcase',
          name: '轻账本',
          subtitle: '月度预算与复盘',
          icon: 'chart.pie.fill',
          accent: 'emerald',
          initialPage: 'home',
          pages: const {},
        );
        final emeraldLight = refineMiniAppShellTheme(
          MiniAppThemeResolver.resolve(
            config: pkg.effectiveTheme,
            legacyAccent: pkg.accent,
            hostBrightness: Brightness.light,
            hostGlassTier: GrassBagGlassTier.liquid,
          ),
          accentKey: 'emerald',
        );

        await tester.pumpWidget(
          _wrapHostApp(
            _ComparisonStage(
              title: 'M2-C v2 浅色对比：清爽微磨砂快捷菜单 + 独立「外观与显示」半模态',
              isDark: false,
              beforeLabel: '快捷菜单 · 微磨砂超椭圆徽章与清爽分组',
              afterLabel: '外观与显示 · 独立清透半模态与苹果清亮色点',
              beforePhone: _buildCleanQuickMenuLightPhone(theme: emeraldLight),
              afterPhone: _buildStandaloneAppearanceLightPhone(
                pkg: pkg,
                theme: emeraldLight,
              ),
            ),
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            boundaryKey: boundaryKey,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));

        expect(tester.takeException(), isNull);
        expect(find.byType(MiniAppAppearanceSheet), findsOneWidget);
        await _maybeSaveScreenshot(
          tester,
          boundaryKey,
          'm2c-v2-compare-quick-menu-and-appearance-light.png',
        );
      },
    );

    testWidgets(
      'renders v2 dark comparison: neutral dark liquid glass Appearance sheet vs live editorial warm-charcoal & coral switch',
      (tester) async {
        const size = Size(840, 948);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final boundaryKey = GlobalKey();
        final defaultPkg = GbMiniAppPackage(
          id: 'm2c-v2-dark-default',
          name: '轻账本',
          subtitle: '月度预算与复盘',
          icon: 'chart.pie.fill',
          accent: 'teal',
          initialPage: 'home',
          pages: const {},
        );
        final customPkg = GbMiniAppPackage(
          id: 'm2c-v2-dark-editorial',
          name: '轻账本',
          subtitle: '月度预算与复盘',
          icon: 'chart.pie.fill',
          accent: 'teal',
          initialPage: 'home',
          pages: const {},
        );

        final defaultStore = MiniAppAppearanceStore();
        await defaultStore.hydrate();
        final customStore = MiniAppAppearanceStore();
        await customStore.setOverride(
          customPkg.id,
          const MiniAppUserThemeOverride(
            colorScheme: MiniAppColorSchemePreference.dark,
            preset: MiniAppThemePreset.editorial,
            accentColor: 'coral',
          ),
        );

        final defaultTheme = refineMiniAppShellTheme(
          MiniAppThemeResolver.resolve(
            config: defaultPkg.effectiveTheme,
            legacyAccent: defaultPkg.accent,
            userOverride: defaultStore.overrideFor(defaultPkg.id),
            hostBrightness: Brightness.dark,
            hostGlassTier: GrassBagGlassTier.liquid,
          ),
          accentKey: 'teal',
        );
        final customTheme = refineMiniAppShellTheme(
          MiniAppThemeResolver.resolve(
            config: customPkg.effectiveTheme,
            legacyAccent: customPkg.accent,
            userOverride: customStore.overrideFor(customPkg.id),
            hostBrightness: Brightness.dark,
            hostGlassTier: GrassBagGlassTier.liquid,
          ),
          accentKey: 'coral',
        );

        await tester.pumpWidget(
          _wrapHostApp(
            _ComparisonStage(
              title: 'M2-C v2 深色对比：纯粹中性液态玻璃 vs 实时切换暖纸杂志与珊瑚点缀',
              isDark: true,
              beforeLabel: '默认 · 液态玻璃（纯净午夜 + 海湾蓝）',
              afterLabel: '实时切换 · 暖纸杂志（温润炭纸 + 珊瑚点缀）',
              beforePhone: _buildDarkAppearanceComparisonPhone(
                pkg: defaultPkg,
                theme: defaultTheme,
                store: defaultStore,
              ),
              afterPhone: _buildDarkAppearanceComparisonPhone(
                pkg: customPkg,
                theme: customTheme,
                store: customStore,
              ),
            ),
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            boundaryKey: boundaryKey,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 450));

        expect(tester.takeException(), isNull);
        expect(find.byType(MiniAppAppearanceSheet), findsNWidgets(2));
        await _maybeSaveScreenshot(
          tester,
          boundaryKey,
          'm2c-v2-compare-appearance-panel-dark.png',
        );
      },
    );
  });
}

// ============================================================================
// Apple iOS 27 M2-A Aligned Comparison Stage Builders
// ============================================================================

class _ComparisonStage extends StatelessWidget {
  const _ComparisonStage({
    required this.title,
    required this.isDark,
    required this.beforeLabel,
    required this.afterLabel,
    required this.beforePhone,
    required this.afterPhone,
  });

  final String title;
  final bool isDark;
  final String beforeLabel;
  final String afterLabel;
  final Widget beforePhone;
  final Widget afterPhone;

  @override
  Widget build(BuildContext context) {
    final bg = isDark ? const Color(0xFF07090E) : const Color(0xFFE7ECF3);
    final titleColor = isDark ? const Color(0xFFF2F5FA) : const Color(0xFF101C28);
    final subColor = isDark ? const Color(0xFF98A4B8) : const Color(0xFF475B6F);
    final frameBorder = isDark
        ? Colors.white.withValues(alpha: 0.11)
        : Colors.black.withValues(alpha: 0.08);

    Widget buildCol(String label, Widget phone, Color pillBg, Color pillFg) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 388),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
              decoration: ShapeDecoration(
                color: pillBg,
                shape: const StadiumBorder(),
              ),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: pillFg,
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Container(
            width: 390,
            height: 844,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(34),
              border: Border.all(color: frameBorder, width: 1.0),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.45 : 0.10),
                  blurRadius: 24,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(33),
              child: phone,
            ),
          ),
        ],
      );
    }

    return Scaffold(
      backgroundColor: bg,
      body: Padding(
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              title,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: titleColor,
              ),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                buildCol(
                  beforeLabel,
                  beforePhone,
                  isDark
                      ? Colors.white.withValues(alpha: 0.07)
                      : Colors.black.withValues(alpha: 0.055),
                  subColor,
                ),
                const SizedBox(width: 20),
                buildCol(
                  afterLabel,
                  afterPhone,
                  isDark
                      ? const Color(0xFF30C48D).withValues(alpha: 0.16)
                      : const Color(0xFF1F9D73).withValues(alpha: 0.12),
                  isDark ? const Color(0xFF63D9AC) : const Color(0xFF1A8762),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Restrained, genuine Apple iOS 27 Mini-App screen built with M2-A primitives:
/// pure neutral glass platters, tabular-figure metrics, restrained frosted icon badges,
/// clean 7-day accent bar chart, and zero cheap full-bleed rainbow gradient blocks!
Widget _buildAppleNativeMiniAppBody({
  required Color accent,
  required bool isDark,
  required Color textColor,
  required Color subTextColor,
  required Color mutedTextColor,
  required Color cardSurface,
  required Color borderColor,
  required String statusLabel,
  bool legacyMode = false,
}) {
  Widget wrapCard({
    required Widget child,
    EdgeInsetsGeometry padding = const EdgeInsets.all(16),
    double radius = 20,
  }) {
    if (legacyMode) {
      return Container(
        padding: padding,
        decoration: BoxDecoration(
          color: cardSurface,
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(color: borderColor, width: 0.6),
        ),
        child: child,
      );
    }
    return GrassBagNeutralGlassCard(
      borderRadius: radius,
      padding: padding,
      child: child,
    );
  }

  Widget buildBadge(IconData icon, Color tint, {double size = 38}) {
    if (legacyMode) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: tint.withValues(alpha: 0.18),
          borderRadius: BorderRadius.circular(11),
        ),
        child: Icon(icon, size: size * 0.46, color: tint),
      );
    }
    return GrassBagFrostedIconBadge(
      icon: icon,
      accent: tint,
      size: size,
    );
  }

  const bars = <(String, double, bool)>[
    ('一', 0.44, false),
    ('二', 0.62, false),
    ('三', 0.50, false),
    ('四', 0.78, false),
    ('五', 0.92, true),
    ('六', 0.68, false),
    ('日', 0.54, false),
  ];

  final Color secondaryTone =
      isDark ? const Color(0xFF64A6FA) : const Color(0xFF2563EB);
  final Color warmTone =
      isDark ? const Color(0xFFF5A623) : const Color(0xFFE08A1E);

  return ListView(
    padding: const EdgeInsets.fromLTRB(16, 20, 16, 28),
    physics: const NeverScrollableScrollPhysics(),
    children: [
      // Clean Apple Native Navigation Header (leaves calm top-right breathing room for capsule)
      Padding(
        padding: const EdgeInsets.only(right: 82),
        child: Row(
          children: [
            buildBadge(CupertinoIcons.chart_pie_fill, accent, size: 40),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '轻账本',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.4,
                      color: textColor,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    statusLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: legacyMode ? mutedTextColor : accent,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),

      const SizedBox(height: 18),

      // Primary Budget Overview Neutral Glass Card with Restrained Accent Progress
      wrapCard(
        padding: const EdgeInsets.all(18),
        radius: 22,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  '本月可用结余',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: subTextColor,
                  ),
                ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 3),
                  decoration: ShapeDecoration(
                    color: accent.withValues(alpha: isDark ? 0.16 : 0.11),
                    shape: const StadiumBorder(),
                  ),
                  child: Text(
                    '预算内 · 68%',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: accent,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(
                    '¥12,480',
                    style: TextStyle(
                      fontSize: 30,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.8,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: textColor,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '/ ¥18,000',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: mutedTextColor,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: Container(
                height: 6,
                color: isDark
                    ? Colors.white.withValues(alpha: 0.08)
                    : const Color(0xFF0E1E32).withValues(alpha: 0.07),
                alignment: Alignment.centerLeft,
                child: FractionallySizedBox(
                  widthFactor: 0.68,
                  child: Container(
                    decoration: BoxDecoration(
                      color: accent,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: _CompactStatCell(
                    label: '本周储蓄率',
                    value: '38.6%',
                    accent: accent,
                    textColor: textColor,
                    mutedColor: mutedTextColor,
                  ),
                ),
                Container(width: 0.5, height: 26, color: borderColor),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(left: 14),
                    child: _CompactStatCell(
                      label: '已记录笔数',
                      value: '42 笔',
                      accent: accent,
                      textColor: textColor,
                      mutedColor: mutedTextColor,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),

      const SizedBox(height: 12),

      // Subtle 7-Day Activity Bar Card (gives clean optical texture behind frosted half-sheets!)
      wrapCard(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        radius: 20,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  '近 7 日节奏',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: textColor,
                  ),
                ),
                const Spacer(),
                Text(
                  '日均 ¥184',
                  style: TextStyle(
                    fontSize: 12,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: mutedTextColor,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            SizedBox(
              height: 74,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (final b in bars)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            Expanded(
                              child: Align(
                                alignment: Alignment.bottomCenter,
                                child: FractionallySizedBox(
                                  heightFactor: b.$2,
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: b.$3
                                          ? accent
                                          : accent.withValues(
                                              alpha: isDark ? 0.28 : 0.24,
                                            ),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              b.$1,
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: b.$3 ? FontWeight.w600 : FontWeight.w500,
                                color: b.$3 ? accent : mutedTextColor,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),

      const SizedBox(height: 12),

      // Grouped Transaction List (clean neutral card + restrained frosted badges)
      wrapCard(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        radius: 20,
        child: Column(
          children: [
            for (final (idx, row) in [
              (CupertinoIcons.bag_fill, '手冲咖啡与简餐', '今天 09:24', '-¥42', accent),
              (CupertinoIcons.tram_fill, '城市轨道交通', '今天 08:40', '-¥6', secondaryTone),
              (CupertinoIcons.book_fill, '设计期刊订阅', '昨天 21:15', '-¥68', warmTone),
              (CupertinoIcons.leaf_arrow_circlepath, '月度定投划转', '周三 10:00', '+¥1,500', accent),
            ].indexed) ...[
              if (idx > 0) Divider(height: 0.5, thickness: 0.5, color: borderColor),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 11),
                child: Row(
                  children: [
                    buildBadge(row.$1, row.$5, size: 36),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            row.$2,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: textColor,
                            ),
                          ),
                          const SizedBox(height: 1.5),
                          Text(
                            row.$3,
                            style: TextStyle(fontSize: 11.5, color: mutedTextColor),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      row.$4,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: row.$4.startsWith('+') ? accent : textColor,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),

      const SizedBox(height: 14),

      // Restrained Primary Action Button carrying the app accent cleanly
      Container(
        height: 44,
        decoration: ShapeDecoration(
          color: accent,
          shape: const StadiumBorder(),
        ),
        alignment: Alignment.center,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              CupertinoIcons.plus,
              size: 16,
              color: MiniAppThemeColorUtils.accessibleOnColor(accent),
            ),
            const SizedBox(width: 6),
            Text(
              '快速记一笔',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: MiniAppThemeColorUtils.accessibleOnColor(accent),
              ),
            ),
          ],
        ),
      ),
    ],
  );
}

class _CompactStatCell extends StatelessWidget {
  const _CompactStatCell({
    required this.label,
    required this.value,
    required this.accent,
    required this.textColor,
    required this.mutedColor,
  });

  final String label;
  final String value;
  final Color accent;
  final Color textColor;
  final Color mutedColor;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 11.5, color: mutedColor)),
        const SizedBox(height: 3),
        Text(
          value,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: textColor,
          ),
        ),
      ],
    );
  }
}

/// BEFORE dark phone: dead black #0A0C10 + legacy opaque hard-gray WeChat pill + ignored emerald accent.
Widget _buildLegacyDarkBeforePhone() {
  return ColoredBox(
    color: const Color(0xFF0A0C10),
    child: Stack(
      fit: StackFit.expand,
      children: [
        _buildAppleNativeMiniAppBody(
          accent: const Color(0xFF56B0EE), // ignored emerald accent
          isDark: true,
          textColor: Colors.white,
          subTextColor: const Color(0xFFA0A9B8),
          mutedTextColor: const Color(0xFF6E7787),
          cardSurface: const Color(0xFF141820),
          borderColor: Colors.white.withValues(alpha: 0.08),
          statusLabel: '默认主题 · 忽略 package.accent',
          legacyMode: true,
        ),
        Positioned(
          top: 22,
          right: 14,
          child: Container(
            width: 76,
            height: 32,
            decoration: BoxDecoration(
              color: const Color(0xBF18202C),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.18),
                width: 0.75,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.36),
                  blurRadius: 14,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Row(
              children: [
                const Expanded(
                  child: Center(
                    child: Icon(CupertinoIcons.ellipsis, size: 15.5, color: Colors.white),
                  ),
                ),
                Container(
                  width: 0.75,
                  height: 14,
                  color: Colors.white.withValues(alpha: 0.18),
                ),
                const Expanded(
                  child: Center(
                    child: Icon(CupertinoIcons.xmark, size: 13.5, color: Colors.white),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}

/// AFTER dark phone: pure neutral midnight slate + sleek 30x30pt liquid glass buttons + restrained Apple Emerald!
Widget _buildModernDarkAfterPhone(MiniAppThemeData theme) {
  final c = theme.colors;
  return MiniAppThemeScope(
    theme: theme,
    child: MiniAppThemeCanvas(
      theme: theme,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _buildAppleNativeMiniAppBody(
            accent: c.primary,
            isDark: true,
            textColor: c.text,
            subTextColor: c.textSecondary,
            mutedTextColor: c.textMuted,
            cardSurface: c.surface,
            borderColor: c.border,
            statusLabel: '翡翠主题 · 仅克制点缀',
          ),
          Positioned(
            top: 22,
            right: 14,
            child: MiniAppFloatingCapsule(
              dockedInNavBar: true,
              tier: GrassBagGlassTier.liquid,
              onOpenMenu: () {},
              onBackOrClose: () {},
            ),
          ),
        ],
      ),
    ),
  );
}

/// Light Phone A: Clean standalone translucent frosted Quick Menu sheet (airy, zero crowded form!).
Widget _buildCleanQuickMenuLightPhone({required MiniAppThemeData theme}) {
  final c = theme.colors;
  final secondaryTone = Color.lerp(c.primary, c.textSecondary, 0.25) ?? c.primary;
  return MiniAppThemeScope(
    theme: theme,
    child: MiniAppThemeCanvas(
      theme: theme,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _buildAppleNativeMiniAppBody(
            accent: c.primary,
            isDark: false,
            textColor: c.text,
            subTextColor: c.textSecondary,
            mutedTextColor: c.textMuted,
            cardSurface: c.surface,
            borderColor: c.border,
            statusLabel: '翡翠主题 · 浅色液态玻璃',
          ),
          Positioned(
            top: 22,
            right: 14,
            child: MiniAppFloatingCapsule(
              tier: GrassBagGlassTier.liquid,
              onOpenMenu: () {},
              onBackOrClose: () {},
            ),
          ),
          Positioned.fill(
            child: ColoredBox(
              color: const Color(0xFF0E1E32).withValues(alpha: 0.14),
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 14),
              child: ClipRSuperellipse(
                borderRadius: BorderRadius.circular(28),
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                  child: GrassBagFresnelGlassSurface(
                    borderRadius: 28,
                    elevated: false,
                    paintTopSheen: false,
                    tintColor: Colors.white.withValues(alpha: 0.72),
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Center(
                          child: Container(
                            width: 36,
                            height: 4,
                            margin: const EdgeInsets.only(bottom: 12),
                            decoration: BoxDecoration(
                              color: const Color(0xFF0E1E32).withValues(alpha: 0.16),
                              borderRadius: BorderRadius.circular(99),
                            ),
                          ),
                        ),
                        Row(
                          children: [
                            GrassBagFrostedIconBadge(
                              icon: CupertinoIcons.chart_pie_fill,
                              accent: c.primary,
                              size: 36,
                            ),
                            const SizedBox(width: 10),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '轻账本',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    color: c.text,
                                  ),
                                ),
                                Text(
                                  'Scripting TSX 原生小程序',
                                  style: TextStyle(fontSize: 11.5, color: c.textMuted),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        Row(
                          children: [
                            for (final item in [
                              (CupertinoIcons.arrow_counterclockwise, '重新运行', c.primary),
                              (CupertinoIcons.sparkles, 'AI 调优', secondaryTone),
                              (CupertinoIcons.lock_shield_fill, '权限', c.ok),
                              (
                                CupertinoIcons.chevron_left_slash_chevron_right,
                                '控制台',
                                const Color(0xFFE08A1E)
                              ),
                            ])
                              Expanded(
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 3),
                                  child: DecoratedBox(
                                    decoration: ShapeDecoration(
                                      color: const Color(0xFF0E1E32).withValues(alpha: 0.036),
                                      shape: RoundedSuperellipseBorder(
                                        borderRadius: BorderRadius.circular(15),
                                      ),
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(vertical: 10),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          GrassBagFrostedIconBadge(
                                            icon: item.$1,
                                            accent: item.$3,
                                            size: 34,
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            item.$2,
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: c.text,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        DecoratedBox(
                          decoration: ShapeDecoration(
                            color: Colors.white.withValues(alpha: 0.65),
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(16),
                              side: BorderSide(
                                color: const Color(0xFF0E1E32).withValues(alpha: 0.055),
                                width: 0.5,
                              ),
                            ),
                          ),
                          child: Column(
                            children: [
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                                child: Row(
                                  children: [
                                    Icon(CupertinoIcons.paintbrush_fill, size: 17, color: c.primary),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            '外观与显示',
                                            style: TextStyle(
                                              fontSize: 14,
                                              fontWeight: FontWeight.w600,
                                              color: c.text,
                                            ),
                                          ),
                                          Text(
                                            '液态玻璃 · 跟随应用',
                                            style: TextStyle(fontSize: 11.5, color: c.textMuted),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Icon(CupertinoIcons.chevron_right, size: 14, color: c.textMuted),
                                  ],
                                ),
                              ),
                              Divider(height: 0.5, thickness: 0.5, color: c.border),
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                                child: Row(
                                  children: [
                                    Icon(CupertinoIcons.xmark_circle_fill, size: 17, color: c.error),
                                    const SizedBox(width: 10),
                                    Text(
                                      '退出小程序',
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                        color: c.error,
                                      ),
                                    ),
                                  ],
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
            ),
          ),
        ],
      ),
    ),
  );
}

/// Light Phone B: Clean standalone translucent「外观与显示」half-sheet (airy, ~44% height, crisp Apple swatches!).
Widget _buildStandaloneAppearanceLightPhone({
  required GbMiniAppPackage pkg,
  required MiniAppThemeData theme,
}) {
  final c = theme.colors;
  return MiniAppThemeScope(
    theme: theme,
    child: MiniAppThemeCanvas(
      theme: theme,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _buildAppleNativeMiniAppBody(
            accent: c.primary,
            isDark: false,
            textColor: c.text,
            subTextColor: c.textSecondary,
            mutedTextColor: c.textMuted,
            cardSurface: c.surface,
            borderColor: c.border,
            statusLabel: '翡翠主题 · 浅色液态玻璃',
          ),
          Positioned(
            top: 22,
            right: 14,
            child: MiniAppFloatingCapsule(
              tier: GrassBagGlassTier.liquid,
              onOpenMenu: () {},
              onBackOrClose: () {},
            ),
          ),
          Positioned.fill(
            child: ColoredBox(
              color: const Color(0xFF0E1E32).withValues(alpha: 0.14),
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 14),
              child: ClipRSuperellipse(
                borderRadius: BorderRadius.circular(28),
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                  child: GrassBagFresnelGlassSurface(
                    borderRadius: 28,
                    elevated: false,
                    paintTopSheen: false,
                    tintColor: Colors.white.withValues(alpha: 0.72),
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Center(
                          child: Container(
                            width: 36,
                            height: 4,
                            margin: const EdgeInsets.only(bottom: 12),
                            decoration: BoxDecoration(
                              color: const Color(0xFF0E1E32).withValues(alpha: 0.16),
                              borderRadius: BorderRadius.circular(99),
                            ),
                          ),
                        ),
                        Row(
                          children: [
                            GrassBagFrostedIconBadge(
                              icon: CupertinoIcons.paintbrush_fill,
                              accent: c.primary,
                              size: 32,
                            ),
                            const SizedBox(width: 10),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '外观与显示',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    color: c.text,
                                  ),
                                ),
                                Text(
                                  '轻账本 · 仅保存至本机偏好',
                                  style: TextStyle(fontSize: 11.5, color: c.textMuted),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        MiniAppAppearanceSheet(
                          package: pkg,
                          tier: GrassBagGlassTier.liquid,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Dark Appearance comparison phone showing pure neutral dark glass vs editorial charcoal + coral.
Widget _buildDarkAppearanceComparisonPhone({
  required GbMiniAppPackage pkg,
  required MiniAppThemeData theme,
  required MiniAppAppearanceStore store,
}) {
  final c = theme.colors;
  final isEditorial = theme.preset == MiniAppThemePreset.editorial;
  return MiniAppThemeScope(
    theme: theme,
    child: MiniAppThemeCanvas(
      theme: theme,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _buildAppleNativeMiniAppBody(
            accent: c.primary,
            isDark: true,
            textColor: c.text,
            subTextColor: c.textSecondary,
            mutedTextColor: c.textMuted,
            cardSurface: c.surface,
            borderColor: c.border,
            statusLabel: isEditorial ? '暖纸杂志 · 珊瑚点缀' : '液态玻璃 · 海湾蓝默认',
          ),
          Positioned(
            top: 22,
            right: 14,
            child: MiniAppFloatingCapsule(
              dockedInNavBar: true,
              tier: theme.glassTier,
              onOpenMenu: () {},
              onBackOrClose: () {},
            ),
          ),
          Positioned.fill(
            child: ColoredBox(
              color: const Color(0xFF05070B).withValues(alpha: 0.28),
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 14),
              child: ClipRSuperellipse(
                borderRadius: BorderRadius.circular(28),
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                  child: GrassBagFresnelGlassSurface(
                    borderRadius: 28,
                    elevated: false,
                    paintTopSheen: false,
                    tintColor: (isEditorial
                            ? const Color(0xFF211D19)
                            : const Color(0xFF1C202B))
                        .withValues(alpha: 0.76),
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Center(
                          child: Container(
                            width: 36,
                            height: 4,
                            margin: const EdgeInsets.only(bottom: 12),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.20),
                              borderRadius: BorderRadius.circular(99),
                            ),
                          ),
                        ),
                        Row(
                          children: [
                            GrassBagFrostedIconBadge(
                              icon: CupertinoIcons.paintbrush_fill,
                              accent: c.primary,
                              size: 32,
                            ),
                            const SizedBox(width: 10),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '外观与显示',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    color: c.text,
                                  ),
                                ),
                                Text(
                                  '轻账本 · ${theme.preset.label}',
                                  style: TextStyle(fontSize: 11.5, color: c.textMuted),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        MiniAppAppearanceSheet(
                          package: pkg,
                          store: store,
                          tier: GrassBagGlassTier.liquid,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
