import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_page_transitions.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityScope;

const String _captureStage = String.fromEnvironment('R36_B1_STAGE');
const String _captureOutDir = String.fromEnvironment('R36_B1_OUT');

/// Rich, colorful active workspace backdrop simulating real content behind
/// modal sheets (vivid aurora orbs, chat bubbles, colorful metric cards,
/// media tiles, and crisp grid accents) so real optical BackdropFilter
/// refraction and neutral ink scrims are immediately legible.
class _RichActiveBackdrop extends StatelessWidget {
  const _RichActiveBackdrop({required this.isDark});

  final bool isDark;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _RichBackdropPainter(isDark: isDark),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _chip('GrassBag', const Color(0xFF0EA5E9), isDark),
                  _chip('Live · 60fps', const Color(0xFF10B981), isDark),
                  _chip('iOS 27', const Color(0xFFF59E0B), isDark),
                ],
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  _colorCard(
                    'Amber',
                    const Color(0xFFF97316),
                    const Color(0xFFFACC15),
                  ),
                  _colorCard(
                    'Emerald',
                    const Color(0xFF059669),
                    const Color(0xFF34D399),
                  ),
                  _colorCard(
                    'Rose',
                    const Color(0xFFE11D48),
                    const Color(0xFFFB7185),
                  ),
                  _colorCard(
                    'Violet',
                    const Color(0xFF7C3AED),
                    const Color(0xFFC084FC),
                  ),
                ],
              ),
              const Spacer(),
              Row(
                children: [
                  Expanded(
                    child: Container(
                      height: 86,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF06B6D4), Color(0xFF3B82F6)],
                        ),
                        borderRadius: BorderRadius.circular(18),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Container(
                      height: 86,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFFEC4899), Color(0xFFF59E0B)],
                        ),
                        borderRadius: BorderRadius.circular(18),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Container(
                      height: 68,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF10B981), Color(0xFF0EA5E9)],
                        ),
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Container(
                      height: 68,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF8B5CF6), Color(0xFFF43F5E)],
                        ),
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(String label, Color color, bool dark) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: dark ? 0.34 : 0.22),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: dark ? Colors.white : const Color(0xFF0F172A),
        ),
      ),
    );
  }

  Widget _colorCard(String label, Color c1, Color c2) {
    return Container(
      width: 110,
      height: 58,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        gradient: LinearGradient(colors: [c1, c2]),
        borderRadius: BorderRadius.circular(14),
      ),
      alignment: Alignment.bottomLeft,
      child: Text(
        label,
        style: const TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: Colors.white,
        ),
      ),
    );
  }
}

class _RichBackdropPainter extends CustomPainter {
  _RichBackdropPainter({required this.isDark});

  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: isDark
              ? const [
                  Color(0xFF1E1B2E),
                  Color(0xFF192430),
                  Color(0xFF2B1E22),
                  Color(0xFF1A2A24),
                ]
              : const [
                  Color(0xFFFFF4E6),
                  Color(0xFFE0F2FE),
                  Color(0xFFFCE7F3),
                  Color(0xFFDCFCE7),
                ],
        ).createShader(Offset.zero & size),
    );

    void orb(Offset center, double radius, Color color) {
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..shader = RadialGradient(
            colors: [color, color.withValues(alpha: 0.0)],
          ).createShader(Rect.fromCircle(center: center, radius: radius)),
      );
    }

    orb(Offset(w * 0.16, h * 0.22), w * 0.42, const Color(0xCCFB923C));
    orb(Offset(w * 0.82, h * 0.26), w * 0.40, const Color(0xCC38BDF8));
    orb(Offset(w * 0.28, h * 0.62), w * 0.45, const Color(0xCCF43F5E));
    orb(Offset(w * 0.74, h * 0.68), w * 0.46, const Color(0xCC10B981));
    orb(Offset(w * 0.50, h * 0.86), w * 0.48, const Color(0xCCA855F7));
    orb(Offset(w * 0.14, h * 0.88), w * 0.36, const Color(0xCCFACC15));

    // Crisp diagonal color stripes so blur strength (30/28 vs 24/22 vs solid)
    // is unmistakably visible right through the glass sheet.
    final stripePaint = Paint()..style = PaintingStyle.fill;
    final palette = [
      const Color(0x88FF6B6B),
      const Color(0x88FFD93D),
      const Color(0x884ECDC4),
      const Color(0x8845B7D1),
      const Color(0x88A78BFA),
      const Color(0x88FB7185),
    ];
    final stripeW = math.max(18.0, w / 16);
    for (var i = 0; i < 16; i++) {
      stripePaint.color = palette[i % palette.length];
      canvas.drawRect(
        Rect.fromLTWH(i * stripeW, h * 0.42, stripeW * 0.62, h * 0.54),
        stripePaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _RichBackdropPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

Widget _buildSheetSampleBody(BuildContext context) {
  final t = GrassBagTokens.of(context);
  return Padding(
    padding: const EdgeInsets.fromLTRB(20, 6, 20, 22),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '当前工作区与模型节点已连接，光学玻璃实时折射底层活跃色彩。',
          style: TextStyle(fontSize: 13.5, height: 1.4, color: t.text2),
        ),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: t.fill1,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            children: [
              Icon(CupertinoIcons.sparkles, size: 18, color: t.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '自适应光学玻璃档位',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    Text(
                      '中性墨色遮罩 · 无冷蓝灰偏色',
                      style: TextStyle(fontSize: 12, color: t.text3),
                    ),
                  ],
                ),
              ),
              Icon(CupertinoIcons.chevron_right, size: 15, color: t.text3),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Container(
                height: 40,
                decoration: BoxDecoration(
                  color: t.fill2,
                  borderRadius: BorderRadius.circular(12),
                ),
                alignment: Alignment.center,
                child: Text(
                  '取消',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: t.text,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Container(
                height: 40,
                decoration: BoxDecoration(
                  color: t.primary,
                  borderRadius: BorderRadius.circular(12),
                ),
                alignment: Alignment.center,
                child: Text(
                  '确认应用',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: t.onPrimary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    ),
  );
}

Widget _buildHarness({
  required GlobalKey<NavigatorState> navKey,
  required GlobalKey boundaryKey,
  required Size viewportSize,
  required Brightness brightness,
  GrassBagAccent accent = GrassBagAccent.teal,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool disableAnimations = false,
  bool reduceTransparency = false,
  bool richBackdrop = false,
}) {
  final tokens = GrassBagTokens.resolve(
    accent,
    brightness,
    highContrast: highContrast,
  );
  return RepaintBoundary(
    key: boundaryKey,
    child: MaterialApp(
      navigatorKey: navKey,
      debugShowCheckedModeBanner: false,
      theme: tokens.toMaterialTheme(),
      builder: (context, child) {
        final media = MediaQuery.of(context);
        return MediaQuery(
          data: media.copyWith(
            size: viewportSize,
            highContrast: highContrast,
            disableAnimations: disableAnimations,
          ),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              reduceTransparency: reduceTransparency,
              child: child ?? const SizedBox.shrink(),
            ),
          ),
        );
      },
      home: Scaffold(
        body: richBackdrop
            ? _RichActiveBackdrop(isDark: brightness == Brightness.dark)
            : const ColoredBox(
                color: Color(0xFF1F6FEB),
                child: Center(child: Text('Active Background')),
              ),
      ),
    ),
  );
}

void _openSheet(
  GlobalKey<NavigatorState> navKey, {
  GrassBagGlassTier? glassTier,
  String title = '模态弹窗设置',
  bool richBody = false,
}) {
  showGrassBagPadSheet<void>(
    navKey.currentContext!,
    title: title,
    glassTier: glassTier,
    builder: richBody
        ? _buildSheetSampleBody
        : (_) => const Padding(
              padding: EdgeInsets.fromLTRB(20, 8, 20, 24),
              child: Text('Sheet Body Content'),
            ),
  );
}

BackdropFilter _findScrimBackdropFilter(WidgetTester tester) {
  return tester.widgetList<BackdropFilter>(find.byType(BackdropFilter)).first;
}

BackdropFilter _findSheetBackdropFilter(WidgetTester tester) {
  final finder = find
      .descendant(
        of: find.byKey(const ValueKey('grassbag-pad-sheet-surface')),
        matching: find.byType(BackdropFilter),
      )
      .first;
  return tester.widget<BackdropFilter>(finder);
}

ColoredBox _findScrimColoredBox(WidgetTester tester) {
  return tester.widget<ColoredBox>(
    find
        .descendant(
          of: find.byType(GestureDetector),
          matching: find.byType(ColoredBox),
        )
        .first,
  );
}

Color _grabberColor(WidgetTester tester) {
  final deco = tester
      .widget<Container>(find.byKey(const ValueKey('grassbag-pad-sheet-grabber')))
      .decoration as BoxDecoration;
  return deco.color!;
}

Future<void> _loadCaptureFonts() async {
  final cupertinoCandidates = [
    'build/unit_test_assets/packages/cupertino_icons/assets/CupertinoIcons.ttf',
    '${Platform.environment['HOME']}/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf',
  ];
  for (final p in cupertinoCandidates) {
    final f = File(p);
    if (f.existsSync()) {
      final loader = FontLoader('packages/cupertino_icons/CupertinoIcons');
      loader.addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
      break;
    }
  }
  const cjkCandidates = [
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ];
  for (final p in cjkCandidates) {
    final f = File(p);
    if (f.existsSync()) {
      final bytes = f.readAsBytesSync();
      for (final fam in [
        'SF Pro Display',
        'SF Pro Text',
        '.AppleSystemUIFont',
        'Roboto',
        'sans-serif',
        'FlutterTest',
        'Ahem',
      ]) {
        final loader = FontLoader(fam);
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
        await loader.load();
      }
      break;
    }
  }
}

Future<void> _saveRepaintPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String path,
) async {
  final boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final bytes = await tester.runAsync(() async {
    final img = await boundary.toImage(pixelRatio: 2.0);
    try {
      final bd = await img.toByteData(format: ui.ImageByteFormat.png);
      return bd!.buffer.asUint8List();
    } finally {
      img.dispose();
    }
  });
  await tester.runAsync(() async {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes!, flush: true);
  });
}

void main() {
  const padSize = Size(1194, 834);
  const phoneSize = Size(412, 915);

  group('R36-B1 Modal Sheet Neutral Glass & Accessibility Matrix', () {
    for (final isPad in [true, false]) {
      final deviceLabel = isPad ? 'iPad' : 'Phone';
      final size = isPad ? padSize : phoneSize;

      for (final brightness in Brightness.values) {
        for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
          testWidgets(
            '$deviceLabel $brightness $tier uses neutral scrim, cardSolid-derived dark tint, and exact blur sigma',
            (tester) async {
              tester.view.devicePixelRatio = 1.0;
              tester.view.physicalSize = size;
              addTearDown(tester.view.reset);

              final navKey = GlobalKey<NavigatorState>();
              final boundaryKey = GlobalKey();
              await tester.pumpWidget(
                _buildHarness(
                  navKey: navKey,
                  boundaryKey: boundaryKey,
                  viewportSize: size,
                  brightness: brightness,
                  accent: GrassBagAccent.amber,
                  tier: tier,
                ),
              );
              await tester.pumpAndSettle();

              _openSheet(navKey, glassTier: tier);
              await tester.pumpAndSettle();

              final tokens = GrassBagTokens.resolve(
                GrassBagAccent.amber,
                brightness,
              );

              // Neutral ink scrim (Colors.black), never cool blue #05080F / #0E1B2B.
              final scrimColor = _findScrimColoredBox(tester).color;
              expect(scrimColor.r, equals(0.0));
              expect(scrimColor.g, equals(0.0));
              expect(scrimColor.b, equals(0.0));
              expect(
                scrimColor.a,
                closeTo(brightness == Brightness.dark ? 0.24 : 0.09, 0.002),
              );

              // Scrim blur stays crisp at sigma 10 with TileMode.clamp.
              expect(
                _findScrimBackdropFilter(tester).filter,
                equals(
                  ui.ImageFilter.blur(
                    sigmaX: 10.0,
                    sigmaY: 10.0,
                    tileMode: ui.TileMode.clamp,
                  ),
                ),
              );

              // Sheet blur sigma matches tier specification.
              final expectedSigma = isPad
                  ? (tier == GrassBagGlassTier.liquid ? 30.0 : 24.0)
                  : (tier == GrassBagGlassTier.liquid ? 28.0 : 22.0);
              final sheetBlur = _findSheetBackdropFilter(tester);
              expect(
                sheetBlur.filter,
                equals(
                  ui.ImageFilter.blur(
                    sigmaX: expectedSigma,
                    sigmaY: expectedSigma,
                    tileMode: ui.TileMode.clamp,
                  ),
                ),
              );

              // Zero Opacity ancestor over sheet BackdropFilter.
              final sheetBlurFinder = find
                  .descendant(
                    of: find.byKey(const ValueKey('grassbag-pad-sheet-surface')),
                    matching: find.byType(BackdropFilter),
                  )
                  .first;
              expect(
                find.ancestor(
                  of: sheetBlurFinder,
                  matching: find.byType(Opacity),
                ),
                findsNothing,
              );

              // Neutral dark tint blended from t.cardSolid (not hardcoded #141E30/#141D2D).
              final fresnel = tester.widget<GrassBagFresnelGlassSurface>(
                find
                    .descendant(
                      of: sheetBlurFinder,
                      matching: find.byType(GrassBagFresnelGlassSurface),
                    )
                    .first,
              );
              final isLiquid = tier == GrassBagGlassTier.liquid;
              final expectedBase = brightness == Brightness.dark
                  ? Color.lerp(tokens.cardSolid, Colors.black, 0.22)!
                  : Colors.white;
              final expectedAlpha = brightness == Brightness.dark
                  ? (isLiquid ? 0.62 : 0.76)
                  : (isLiquid ? 0.70 : 0.84);
              expect(fresnel.tintColor, isNotNull);
              expect(fresnel.tintColor!.r, closeTo(expectedBase.r, 0.01));
              expect(fresnel.tintColor!.g, closeTo(expectedBase.g, 0.01));
              expect(fresnel.tintColor!.b, closeTo(expectedBase.b, 0.01));
              expect(fresnel.tintColor!.a, closeTo(expectedAlpha, 0.01));

              // Neutral grabber bar color (no 0x280E1E32 blue tint).
              final grabber = _grabberColor(tester);
              if (brightness == Brightness.dark) {
                expect(grabber.r, equals(1.0));
                expect(grabber.g, equals(1.0));
                expect(grabber.b, equals(1.0));
                expect(grabber.a, closeTo(0.28, 0.01));
              } else {
                expect(grabber.r, equals(0.0));
                expect(grabber.g, equals(0.0));
                expect(grabber.b, equals(0.0));
                expect(grabber.a, closeTo(0.18, 0.01));
              }
            },
          );
        }

        for (final mode in ['solid', 'highContrast']) {
          testWidgets(
            '$deviceLabel $brightness $mode uses zero BackdropFilter, t.cardSolid, and clear sep/sepStrong border',
            (tester) async {
              tester.view.devicePixelRatio = 1.0;
              tester.view.physicalSize = size;
              addTearDown(tester.view.reset);

              final isHC = mode == 'highContrast';
              final navKey = GlobalKey<NavigatorState>();
              final boundaryKey = GlobalKey();
              await tester.pumpWidget(
                _buildHarness(
                  navKey: navKey,
                  boundaryKey: boundaryKey,
                  viewportSize: size,
                  brightness: brightness,
                  tier: isHC ? GrassBagGlassTier.liquid : GrassBagGlassTier.solid,
                  highContrast: isHC,
                ),
              );
              await tester.pumpAndSettle();

              _openSheet(
                navKey,
                glassTier:
                    isHC ? GrassBagGlassTier.liquid : GrassBagGlassTier.solid,
              );
              await tester.pumpAndSettle();

              expect(find.byType(BackdropFilter), findsNothing);

              final tokens = GrassBagTokens.resolve(
                GrassBagAccent.teal,
                brightness,
                highContrast: isHC,
              );
              final decoFinder = isPad
                  ? find.byKey(const ValueKey('grassbag-pad-sheet-outer-deco'))
                  : find.byKey(const ValueKey('grassbag-pad-sheet-surface'));
              final deco =
                  tester.widget<DecoratedBox>(decoFinder).decoration
                      as ShapeDecoration;
              expect(deco.color, equals(tokens.cardSolid));

              final shape = deco.shape as RoundedSuperellipseBorder;
              expect(shape.side.color, equals(isHC ? tokens.sepStrong : tokens.sep));
              expect(shape.side.width, equals(isHC ? 1.0 : 0.5));

              if (isPad) {
                if (brightness == Brightness.dark) {
                  expect(deco.shadows, isNull);
                } else {
                  expect(deco.shadows, isNotNull);
                  expect(deco.shadows!.length, equals(1));
                  expect(deco.shadows!.first.color.a, lessThanOrEqualTo(0.08));
                }
              }

              // High contrast elevates grabber visibility.
              final grabber = _grabberColor(tester);
              if (brightness == Brightness.dark) {
                expect(grabber.a, closeTo(isHC ? 0.56 : 0.28, 0.01));
              } else {
                expect(grabber.a, closeTo(isHC ? 0.42 : 0.18, 0.01));
              }
            },
          );
        }

        for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
          testWidgets(
            '$deviceLabel $brightness $tier keeps constant blur sigma mid-fade under reduceMotion',
            (tester) async {
              tester.view.devicePixelRatio = 1.0;
              tester.view.physicalSize = size;
              addTearDown(tester.view.reset);

              final navKey = GlobalKey<NavigatorState>();
              final boundaryKey = GlobalKey();
              await tester.pumpWidget(
                _buildHarness(
                  navKey: navKey,
                  boundaryKey: boundaryKey,
                  viewportSize: size,
                  brightness: brightness,
                  tier: tier,
                  disableAnimations: true,
                ),
              );
              await tester.pumpAndSettle();

              _openSheet(navKey, glassTier: tier);
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 90));

              final expectedSigma = isPad
                  ? (tier == GrassBagGlassTier.liquid ? 30.0 : 24.0)
                  : (tier == GrassBagGlassTier.liquid ? 28.0 : 22.0);
              final midBlur = _findSheetBackdropFilter(tester);
              expect(
                midBlur.filter,
                equals(
                  ui.ImageFilter.blur(
                    sigmaX: expectedSigma,
                    sigmaY: expectedSigma,
                    tileMode: ui.TileMode.clamp,
                  ),
                ),
                reason:
                    'reduceMotion must hold blur constant during fade-in (no dynamic pulsing blur)',
              );
            },
          );
        }
      }
    }

    testWidgets(
      'R36-B1 2x visual captures (enabled via R36_B1_STAGE & R36_B1_OUT)',
      (tester) async {
        if (_captureStage.isEmpty || _captureOutDir.isEmpty) {
          return;
        }
        await _loadCaptureFonts();
        const capturePhone = Size(390, 520);
        const capturePad = Size(840, 520);

        for (final isPad in [false, true]) {
          final size = isPad ? capturePad : capturePhone;
          final form = isPad ? 'ipad' : 'phone';
          for (final brightness in [Brightness.light, Brightness.dark]) {
            final themeName = brightness == Brightness.dark ? 'dark' : 'light';
            for (final tier in [
              GrassBagGlassTier.liquid,
              GrassBagGlassTier.frosted,
              GrassBagGlassTier.solid,
            ]) {
              tester.view.devicePixelRatio = 1.0;
              tester.view.physicalSize = size;
              addTearDown(tester.view.reset);

              final navKey = GlobalKey<NavigatorState>();
              final boundaryKey = GlobalKey();
              await tester.pumpWidget(
                _buildHarness(
                  navKey: navKey,
                  boundaryKey: boundaryKey,
                  viewportSize: size,
                  brightness: brightness,
                  accent: GrassBagAccent.teal,
                  tier: tier,
                  richBackdrop: true,
                ),
              );
              await tester.pumpAndSettle();

              _openSheet(
                navKey,
                glassTier: tier,
                title: '${isPad ? "iPad" : "Phone"} · ${tier.name.toUpperCase()}',
                richBody: true,
              );
              await tester.pumpAndSettle();

              final outPath =
                  '$_captureOutDir/${_captureStage}_${form}_${themeName}_${tier.name}.png';
              await _saveRepaintPng(tester, boundaryKey, outPath);
            }
          }
        }
      },
    );
  });
}
