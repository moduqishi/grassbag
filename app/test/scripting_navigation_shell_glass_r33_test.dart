import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_navigation_shell.dart';

bool _fontsLoaded = false;
const List<String> _kFallbackFamilies = ['HiraginoSansGB', 'ArialUnicode'];

Future<void> _loadRealMacOsFontsIfPresent() async {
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

  await loadSingle('Roboto', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('.AppleSystemUIFont', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemText', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemDisplay', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle(
    'ArialUnicode',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  );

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
                  : Directory(
                      pkgConfig.parent.uri.resolve(rootUri).toFilePath(),
                    );
              final ttf = File('${pkgDir.path}/assets/CupertinoIcons.ttf');
              if (ttf.existsSync()) {
                await loadSingle(
                  'packages/cupertino_icons/CupertinoIcons',
                  ttf.path,
                );
                await loadSingle('CupertinoIcons', ttf.path);
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
}

Widget _wrapHost({
  required Widget child,
  required Brightness brightness,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool disableAnimations = true,
  Size logicalSize = const Size(420, 640),
  EdgeInsets safePadding = const EdgeInsets.only(top: 16, bottom: 16),
}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  final miniTheme = MiniAppThemeResolver.resolve(
    hostBrightness: brightness,
    hostTokens: tokens,
    hostGlassTier: tier,
    highContrast: highContrast,
    reduceTransparency: reduceTransparency,
    solidTier: tier == GrassBagGlassTier.solid,
    reduceMotion: disableAnimations,
  );
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: tokens.toMaterialTheme().copyWith(
          textTheme: tokens.toMaterialTheme().textTheme.apply(
                fontFamily: 'Roboto',
                fontFamilyFallback: _kFallbackFamilies,
              ),
        ),
    home: MediaQuery(
      data: MediaQueryData(
        size: logicalSize,
        devicePixelRatio: 2.0,
        padding: safePadding,
        viewPadding: safePadding,
        highContrast: highContrast,
        disableAnimations: disableAnimations,
      ),
      child: DefaultTextStyle.merge(
        style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
        child: GrassBagGlassTierScope(
          tier: tier,
          child: MiniAppThemeScope(
            theme: miniTheme,
            child: Scaffold(
              backgroundColor: miniTheme.colors.background,
              body: child,
            ),
          ),
        ),
      ),
    ),
  );
}

List<ScriptingTabBarItem> _sampleTabs() => const [
      ScriptingTabBarItem(
        label: '探索',
        icon: CupertinoIcons.compass,
      ),
      ScriptingTabBarItem(
        label: '精选',
        icon: CupertinoIcons.sparkles,
        badge: '3',
      ),
      ScriptingTabBarItem(
        label: '空间',
        icon: CupertinoIcons.square_grid_2x2,
      ),
      ScriptingTabBarItem(
        label: '我的',
        icon: CupertinoIcons.person_crop_circle,
      ),
    ];

class _VibrantBackdropPainter extends CustomPainter {
  const _VibrantBackdropPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: isDark
              ? const [
                  Color(0xFF0A1628),
                  Color(0xFF10344A),
                  Color(0xFF1D4E5F),
                  Color(0xFF2B2446),
                  Color(0xFF0D1D2C),
                ]
              : const [
                  Color(0xFFD8F0FF),
                  Color(0xFFA8E0EA),
                  Color(0xFFFDE3C8),
                  Color(0xFFD4C9F7),
                  Color(0xFFCDEEE3),
                ],
          stops: const [0.0, 0.25, 0.54, 0.78, 1.0],
        ).createShader(rect),
    );

    final sun = Offset(size.width * 0.72, size.height * 0.22);
    canvas.drawCircle(
      sun,
      size.width * 0.42,
      Paint()
        ..shader = RadialGradient(
          colors: isDark
              ? [
                  const Color(0xFF38BDF8).withValues(alpha: 0.42),
                  const Color(0xFF14B8A6).withValues(alpha: 0.16),
                  Colors.transparent,
                ]
              : [
                  const Color(0xFFFFD89B).withValues(alpha: 0.85),
                  const Color(0xFF7DD3FC).withValues(alpha: 0.35),
                  Colors.transparent,
                ],
        ).createShader(Rect.fromCircle(center: sun, radius: size.width * 0.42)),
    );

    final bottomGlow = Offset(size.width * 0.30, size.height * 0.88);
    canvas.drawCircle(
      bottomGlow,
      size.width * 0.48,
      Paint()
        ..shader = RadialGradient(
          colors: isDark
              ? [
                  const Color(0xFF818CF8).withValues(alpha: 0.45),
                  const Color(0xFF2DD4BF).withValues(alpha: 0.24),
                  Colors.transparent,
                ]
              : [
                  const Color(0xFF38BDF8).withValues(alpha: 0.55),
                  const Color(0xFFFB923C).withValues(alpha: 0.32),
                  Colors.transparent,
                ],
        ).createShader(
          Rect.fromCircle(center: bottomGlow, radius: size.width * 0.48),
        ),
    );

    // Architectural crisp color stripes right under the floating Dock so
    // refraction, bevel edge clarity, and dark-mode shadow cleanliness show clearly.
    final barPaint = Paint()..strokeCap = StrokeCap.round;
    final rng = math.Random(2027);
    for (var i = 0; i < 16; i++) {
      final y = size.height * (0.58 + i * 0.025);
      final w = 64.0 + rng.nextDouble() * 140.0;
      final x = rng.nextDouble() * (size.width - w);
      barPaint
        ..color = Color.lerp(
          isDark ? const Color(0xFF22D3EE) : const Color(0xFF0EA5E9),
          isDark ? const Color(0xFFF472B6) : const Color(0xFFF97316),
          i / 15.0,
        )!
            .withValues(alpha: isDark ? 0.34 : 0.40)
        ..strokeWidth = 6.0;
      canvas.drawLine(Offset(x, y), Offset(x + w, y), barPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _VibrantBackdropPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

Widget _buildRichFeedPage(bool isDark) {
  final textPrimary =
      isDark ? const Color(0xFFF8FAFC) : const Color(0xFF0F172A);
  final textSub = isDark ? const Color(0xFFCBD5E1) : const Color(0xFF334155);
  final cardBg = isDark
      ? const Color(0xFF0F172A).withValues(alpha: 0.42)
      : Colors.white.withValues(alpha: 0.54);

  return Stack(
    fit: StackFit.expand,
    children: [
      CustomPaint(painter: _VibrantBackdropPainter(isDark: isDark)),
      ListView(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 24),
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: cardBg,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '液态玻璃光学折射舞台',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '真实渐变与高对比内容穿底折射，用于检视悬浮 TabBar 与交互 Sheet 关闭按钮三档材质表现。',
                  style: TextStyle(fontSize: 13, color: textSub),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          for (var i = 0; i < 4; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Container(
                height: 82,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      HSVColor.fromAHSV(
                        isDark ? 0.52 : 0.62,
                        (180 + i * 48) % 360,
                        0.68,
                        isDark ? 0.55 : 0.94,
                      ).toColor(),
                      HSVColor.fromAHSV(
                        isDark ? 0.42 : 0.54,
                        (225 + i * 48) % 360,
                        0.62,
                        isDark ? 0.45 : 0.90,
                      ).toColor(),
                    ],
                  ),
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 46,
                      height: 46,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: isDark ? 0.22 : 0.62),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Icon(
                        [
                          CupertinoIcons.waveform_path_ecg,
                          CupertinoIcons.sun_max_fill,
                          CupertinoIcons.drop_fill,
                          CupertinoIcons.sparkles,
                        ][i],
                        color: textPrimary,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            ['光学边缘层', '晴空漫射卡', '青玉折光带', '星云渐变块'][i],
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: textPrimary,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '高饱和彩条穿底测试 · 卡片 ${i + 1}',
                            style: TextStyle(fontSize: 12, color: textSub),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    ],
  );
}

Widget _buildShowcasePanel({
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  bool reduceTransparency = false,
  String? label,
}) {
  final isDark = brightness == Brightness.dark;
  return _wrapHost(
    brightness: brightness,
    tier: tier,
    highContrast: highContrast,
    reduceTransparency: reduceTransparency,
    logicalSize: const Size(400, 560),
    child: Column(
      children: [
        // Top stage: unobstructed Floating TabBar over vibrant scrolling content.
        SizedBox(
          height: 228,
          child: ClipRRect(
            borderRadius: const BorderRadius.vertical(bottom: Radius.circular(20)),
            child: ScriptingFloatingGlassTabBar(
              items: _sampleTabs(),
              selectedIndex: 1,
              onSelected: (_) {},
              tier: tier,
              children: [
                _buildRichFeedPage(isDark),
                _buildRichFeedPage(isDark),
                _buildRichFeedPage(isDark),
                _buildRichFeedPage(isDark),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        // Bottom stage: unobstructed Interactive Sheet with circular close button + Solid card.
        Expanded(
          child: ScriptingInteractiveSheet(
            isPresented: true,
            title: label ?? '三档液态玻璃面板',
            detents: const [ScriptingSheetDetent.large],
            tier: tier,
            onDismiss: () {},
            backgroundChild:
                CustomPaint(painter: _VibrantBackdropPainter(isDark: isDark)),
            sheetChild: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '档位：${tier.name}${reduceTransparency ? ' · 降低透明度' : ''}${highContrast ? ' · 高对比' : ''}',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: isDark
                        ? const Color(0xFFF1F5F9)
                        : const Color(0xFF0F172A),
                  ),
                ),
                const SizedBox(height: 10),
                ScriptingIos27GlassSurface(
                  tier: tier,
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    children: [
                      Icon(
                        CupertinoIcons.checkmark_shield_fill,
                        size: 19,
                        color: isDark
                            ? const Color(0xFF5EEAD4)
                            : const Color(0xFF0F766E),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Solid / 降低透明度降级卡片：无深色脏黑影',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: isDark
                                ? const Color(0xFFE2E8F0)
                                : const Color(0xFF1E293B),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  '右上角关闭按钮：${reduceTransparency ? '实色无脏影降级' : (highContrast ? '高对比描边降级' : '三档圆形液态玻璃')}',
                  style: TextStyle(
                    fontSize: 12,
                    color: isDark
                        ? const Color(0xFF94A3B8)
                        : const Color(0xFF475569),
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

Future<void> _captureBoundaryPng(
  WidgetTester tester,
  GlobalKey key,
  String outputPath, {
  double pixelRatio = 2.0,
}) async {
  await tester.runAsync(() async {
    final renderObj =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await renderObj.toImage(pixelRatio: pixelRatio);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final outFile = File(outputPath);
    outFile.parent.createSync(recursive: true);
    await outFile.writeAsBytes(byteData!.buffer.asUint8List());
  });
}

DecoratedBox? _findRestingLensBox(WidgetTester tester) {
  final tabBar = find.byKey(const ValueKey('scripting-floating-tab-bar'));
  final boxes = tester.widgetList<DecoratedBox>(
    find.descendant(of: tabBar, matching: find.byType(DecoratedBox)),
  );
  for (final box in boxes) {
    final dec = box.decoration;
    if (dec is ShapeDecoration && dec.shape is StadiumBorder) {
      final side = (dec.shape as StadiumBorder).side;
      if ((side.width - 0.6).abs() < 0.1 || (side.width - 0.65).abs() < 0.1) {
        return box;
      }
    }
  }
  return null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null;
    debugDefaultTargetPlatformOverride = null;
  });

  group('R33-B2 ScriptingNavigationShell liquid glass polish', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.light ? 'light' : 'dark';
      final isDark = brightness == Brightness.dark;

      testWidgets(
        'Floating TabBar converges highlight angle and drops dark dirty shadow ($mode)',
        (tester) async {
        GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        try {
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              child: ScriptingFloatingGlassTabBar(
                items: _sampleTabs(),
                selectedIndex: 1,
                onSelected: (_) {},
                tier: GrassBagGlassTier.liquid,
                children: [
                  _buildRichFeedPage(isDark),
                  _buildRichFeedPage(isDark),
                  _buildRichFeedPage(isDark),
                  _buildRichFeedPage(isDark),
                ],
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 100));

          final kyantSurface = tester.widget<KyantInteractiveGlassSurface>(
            find.descendant(
              of: find.byKey(const ValueKey('scripting-floating-tab-bar')),
              matching: find.byType(KyantInteractiveGlassSurface),
            ),
          );
          final style = kyantSurface.style;

          // No 45-degree diagonal specular slash.
          expect(style.highlightAngleDeg.abs(), equals(90.0));
          expect(style.specularSheen, lessThanOrEqualTo(isDark ? 0.30 : 0.40));
          expect(style.highlightAlpha, lessThanOrEqualTo(isDark ? 0.50 : 0.72));
          if (isDark) {
            expect(style.ambientEdgeDarken, equals(0.0));
            expect(style.shadows, isEmpty);
          } else {
            expect(style.shadows, isNotEmpty);
            for (final s in style.shadows) {
              expect(s.color.a, lessThanOrEqualTo(0.08));
              expect(s.blurRadius, lessThanOrEqualTo(18.0));
            }
          }

          // Resting capsule lens drops dirty black shadow in dark mode.
          final lensBox = _findRestingLensBox(tester);
          expect(lensBox, isNotNull);
          final lensDec = lensBox!.decoration as ShapeDecoration;
          if (isDark) {
            expect(lensDec.shadows, isNull);
          } else {
            expect(lensDec.shadows, isNotNull);
            for (final s in lensDec.shadows!) {
              expect(s.color.a, lessThanOrEqualTo(0.06));
              expect(s.blurRadius, lessThanOrEqualTo(10.0));
            }
          }
        } finally {
          GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null;
          debugDefaultTargetPlatformOverride = null;
        }
        },
      );

      testWidgets(
        'ScriptingIos27GlassSurface solid/reduceTransparency fallback omits dark dirty shadow ($mode)',
        (tester) async {
          for (final reduceTransparency in [false, true]) {
            await tester.pumpWidget(
              _wrapHost(
                brightness: brightness,
                tier: GrassBagGlassTier.solid,
                reduceTransparency: reduceTransparency,
                child: ScriptingIos27GlassSurface(
                  key: const ValueKey('test-solid-surface'),
                  tier: GrassBagGlassTier.solid,
                  elevatedShadow: true,
                  child: const SizedBox(width: 160, height: 64),
                ),
              ),
            );
            await tester.pump();

            final decorated = tester.widget<DecoratedBox>(
              find.descendant(
                of: find.byKey(const ValueKey('test-solid-surface')),
                matching: find.byType(DecoratedBox),
              ),
            );
            final dec = decorated.decoration as ShapeDecoration;
            // resolveMiniAppShellTheme enables reduceTransparency for solid tier,
            // so both solid and reduceTransparency omit elevated shadows cleanly.
            expect(dec.shadows, isNull);
          }

          // When !usesGlass is triggered via useBackdropFilter: false (not
          // solid/reduceTransparency), dark mode omits shadows while light mode
          // keeps only a gentle low-alpha elevation shadow.
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              child: const ScriptingIos27GlassSurface(
                key: ValueKey('test-no-backdrop-surface'),
                tier: GrassBagGlassTier.liquid,
                useBackdropFilter: false,
                elevatedShadow: true,
                child: SizedBox(width: 160, height: 64),
              ),
            ),
          );
          await tester.pump();
          final nbDecorated = tester.widget<DecoratedBox>(
            find.descendant(
              of: find.byKey(const ValueKey('test-no-backdrop-surface')),
              matching: find.byType(DecoratedBox),
            ),
          );
          final nbDec = nbDecorated.decoration as ShapeDecoration;
          if (isDark) {
            expect(nbDec.shadows, isNull);
          } else {
            expect(nbDec.shadows, isNotNull);
            for (final s in nbDec.shadows!) {
              expect(s.color.a, lessThanOrEqualTo(0.06));
              expect(s.blurRadius, lessThanOrEqualTo(14.0));
            }
          }
        },
      );

      testWidgets(
        'Interactive Sheet close button uses 3-tier circular liquid glass and respects a11y ($mode)',
        (tester) async {
          var dismissed = 0;

          // Default sheet (fullScreenCover: false) keeps close button on
          // ScriptingIos27GlassSurface(isCircle: true) with useBackdropFilter: false
          // so it avoids a nested GrassBagGlass backdrop pass inside the glass sheet.
          for (final tier in GrassBagGlassTier.values) {
            await tester.pumpWidget(
              _wrapHost(
                brightness: brightness,
                tier: tier,
                child: ScriptingInteractiveSheet(
                  isPresented: true,
                  title: '测试面板',
                  tier: tier,
                  onDismiss: () => dismissed++,
                  backgroundChild: const SizedBox.shrink(),
                  sheetChild: const Text('内容'),
                ),
              ),
            );
            await tester.pump(const Duration(milliseconds: 100));

            final closeTap =
                find.byKey(const ValueKey('scripting-interactive-sheet-close'));
            final closeSurfaceFinder = find.descendant(
              of: closeTap,
              matching: find.byType(ScriptingIos27GlassSurface),
            );
            expect(closeSurfaceFinder, findsOneWidget);
            final closeSurface =
                tester.widget<ScriptingIos27GlassSurface>(closeSurfaceFinder);
            expect(closeSurface.isCircle, isTrue);
            expect(closeSurface.useBackdropFilter, isFalse);
            expect(closeSurface.clearGlass, isTrue);
            expect(closeSurface.elevatedShadow, isFalse);
            expect(
              find.descendant(
                of: closeSurfaceFinder,
                matching: find.byType(GrassBagGlass),
              ),
              findsNothing,
            );
            final box = tester.widget<DecoratedBox>(
              find.descendant(
                of: closeSurfaceFinder,
                matching: find.byType(DecoratedBox),
              ),
            );
            final dec = box.decoration as ShapeDecoration;
            expect(dec.shape, isA<CircleBorder>());
            expect(dec.shadows, isNull);
          }

          await tester.tap(
            find.byKey(const ValueKey('scripting-interactive-sheet-close')),
          );
          await tester.pump();
          expect(dismissed, equals(1));

          // fullScreenCover: true enables full 3-tier GrassBagGlass on the
          // circular close button because the cover backdrop is solid.
          for (final tier in GrassBagGlassTier.values) {
            await tester.pumpWidget(
              _wrapHost(
                brightness: brightness,
                tier: tier,
                child: ScriptingInteractiveSheet(
                  isPresented: true,
                  fullScreenCover: true,
                  title: '全屏面板',
                  tier: tier,
                  onDismiss: () {},
                  backgroundChild: const SizedBox.shrink(),
                  sheetChild: const Text('内容'),
                ),
              ),
            );
            await tester.pump(const Duration(milliseconds: 100));

            final closeSurfaceFinder = find.descendant(
              of: find.byKey(
                const ValueKey('scripting-interactive-sheet-close'),
              ),
              matching: find.byType(ScriptingIos27GlassSurface),
            );
            final closeSurface =
                tester.widget<ScriptingIos27GlassSurface>(closeSurfaceFinder);
            expect(closeSurface.isCircle, isTrue);
            expect(closeSurface.useBackdropFilter, isTrue);

            if (tier == GrassBagGlassTier.solid) {
              expect(
                find.descendant(
                  of: closeSurfaceFinder,
                  matching: find.byType(GrassBagGlass),
                ),
                findsNothing,
              );
            } else {
              final glass = tester.widget<GrassBagGlass>(
                find.descendant(
                  of: closeSurfaceFinder,
                  matching: find.byType(GrassBagGlass),
                ),
              );
              expect(glass.tier, equals(tier));
              expect(glass.isOval, isTrue);
            }
          }

          // reduceTransparency degrades close button to solid circle without glass.
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              reduceTransparency: true,
              child: ScriptingInteractiveSheet(
                isPresented: true,
                fullScreenCover: true,
                title: '降低透明度',
                tier: GrassBagGlassTier.liquid,
                onDismiss: () {},
                backgroundChild: const SizedBox.shrink(),
                sheetChild: const Text('内容'),
              ),
            ),
          );
          await tester.pump();
          final rtClose = find.descendant(
            of: find.byKey(const ValueKey('scripting-interactive-sheet-close')),
            matching: find.byType(ScriptingIos27GlassSurface),
          );
          expect(
            find.descendant(of: rtClose, matching: find.byType(GrassBagGlass)),
            findsNothing,
          );
          final rtDec = tester
              .widget<DecoratedBox>(
                find.descendant(
                  of: rtClose,
                  matching: find.byType(DecoratedBox),
                ),
              )
              .decoration as ShapeDecoration;
          expect(rtDec.shadows, isNull);

          // highContrast degrades close button to solid circle with borderStrong.
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              highContrast: true,
              child: ScriptingInteractiveSheet(
                isPresented: true,
                fullScreenCover: true,
                title: '高对比度',
                tier: GrassBagGlassTier.liquid,
                onDismiss: () {},
                backgroundChild: const SizedBox.shrink(),
                sheetChild: const Text('内容'),
              ),
            ),
          );
          await tester.pump();
          final hcClose = find.descendant(
            of: find.byKey(const ValueKey('scripting-interactive-sheet-close')),
            matching: find.byType(ScriptingIos27GlassSurface),
          );
          expect(
            find.descendant(of: hcClose, matching: find.byType(GrassBagGlass)),
            findsNothing,
          );
          final hcDec = tester
              .widget<DecoratedBox>(
                find.descendant(
                  of: hcClose,
                  matching: find.byType(DecoratedBox),
                ),
              )
              .decoration as ShapeDecoration;
          expect(hcDec.shape, isA<CircleBorder>());
          expect(hcDec.shadows, isNull);
          final hcBorder = (hcDec.shape as CircleBorder).side;
          final hcTheme = resolveMiniAppShellTheme(
            tester.element(hcClose),
            tier: GrassBagGlassTier.liquid,
          );
          expect(hcBorder.color, equals(hcTheme.colors.borderStrong));
          final hcIcon = tester.widget<Icon>(
            find.descendant(of: hcClose, matching: find.byType(Icon)),
          );
          expect(hcIcon.color, equals(hcTheme.colors.text));
        },
      );
    }

    testWidgets(
      'Optional 2x light/dark capture for R33-B2 visual review',
      (tester) async {
        final captureDir = Platform.environment['R33_B2_CAPTURE_DIR'];
        if (captureDir == null || captureDir.trim().isEmpty) return;

        await tester.runAsync(_loadRealMacOsFontsIfPresent);
        GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        tester.view.devicePixelRatio = 2.0;
        tester.view.physicalSize = const Size(2560, 1280);
        try {
          for (final brightness in [Brightness.light, Brightness.dark]) {
            final mode = brightness == Brightness.light ? 'light' : 'dark';
            final key = GlobalKey();
            final isDark = brightness == Brightness.dark;

            await tester.pumpWidget(
              MaterialApp(
                debugShowCheckedModeBanner: false,
                home: RepaintBoundary(
                  key: key,
                  child: ColoredBox(
                    color: isDark
                        ? const Color(0xFF070E17)
                        : const Color(0xFFEAF2F8),
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceAround,
                            children: [
                              for (final title in [
                                'Liquid · 悬浮 TabBar + 交互 Sheet',
                                'Frosted · 柔和磨砂档',
                                'Solid · 降低透明度降级',
                              ])
                                Text(
                                  title,
                                  style: TextStyle(
                                    fontFamily: 'Roboto',
                                    fontFamilyFallback: _kFallbackFamilies,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                    decoration: TextDecoration.none,
                                    color: isDark
                                        ? const Color(0xFFF1F5F9)
                                        : const Color(0xFF0F172A),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                            children: [
                              for (final spec in [
                                (GrassBagGlassTier.liquid, false, 'Liquid · 液态玻璃'),
                                (GrassBagGlassTier.frosted, false, 'Frosted · 磨砂玻璃'),
                                (GrassBagGlassTier.solid, true, 'Solid · 降低透明度'),
                              ])
                                SizedBox(
                                  width: 400,
                                  height: 540,
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(28),
                                    child: _buildShowcasePanel(
                                      brightness: brightness,
                                      tier: spec.$1,
                                      reduceTransparency: spec.$2,
                                      label: spec.$3,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump(const Duration(milliseconds: 120));
            await tester.pump(const Duration(milliseconds: 120));
            await _captureBoundaryPng(
              tester,
              key,
              '$captureDir/r33_b2_${mode}_panel.png',
            );
          }
        } finally {
          tester.view.reset();
          GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null;
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });
}
