import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_style_modifier.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

bool _fontsLoaded = false;

Future<void> _loadRealFontsIfAvailable() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        try {
          loader.addFont(
            Future<ByteData>.value(ByteData.sublistView(await f.readAsBytes())),
          );
          added = true;
        } catch (_) {}
      }
    }
    if (added) {
      try {
        await loader.load();
      } catch (_) {}
    }
  }

  const sansWithCjk = [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ];
  await tryLoad('SFPro', sansWithCjk);
  await tryLoad('.SF Pro Text', sansWithCjk);
  await tryLoad('.SF UI Text', sansWithCjk);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
}

Widget _wrapHost({
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required Widget child,
  bool highContrast = false,
  bool reduceTransparency = false,
}) {
  final isDark = brightness == Brightness.dark;
  final baseTokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = baseTokens.toMaterialTheme();
  final effectiveTier =
      (highContrast || reduceTransparency) ? GrassBagGlassTier.solid : tier;
  final miniTheme = MiniAppThemeResolver.resolve(
    config: MiniAppThemeConfig(
      preset: effectiveTier == GrassBagGlassTier.solid
          ? MiniAppThemePreset.solidNative
          : (effectiveTier == GrassBagGlassTier.frosted
              ? MiniAppThemePreset.editorial
              : MiniAppThemePreset.liquidGlass),
      surfaceStyle: effectiveTier == GrassBagGlassTier.solid
          ? MiniAppSurfaceStyle.solid
          : (effectiveTier == GrassBagGlassTier.frosted
              ? MiniAppSurfaceStyle.frosted
              : MiniAppSurfaceStyle.liquidGlass),
      colorScheme: isDark
          ? MiniAppColorSchemePreference.dark
          : MiniAppColorSchemePreference.light,
    ),
    hostBrightness: brightness,
    hostTokens: baseTokens,
    hostGlassTier: effectiveTier,
    highContrast: highContrast,
    reduceTransparency: reduceTransparency,
    solidTier: effectiveTier == GrassBagGlassTier.solid,
  );

  return Directionality(
    textDirection: TextDirection.ltr,
    child: MediaQuery(
      data: MediaQueryData(
        size: const Size(420, 320),
        devicePixelRatio: 2.0,
        platformBrightness: brightness,
        highContrast: highContrast,
      ),
      child: Theme(
        data: baseTheme,
        child: GlassAccessibilityScope(
          reduceTransparency: reduceTransparency || highContrast,
          child: GrassBagGlassTierScope(
            tier: effectiveTier,
            child: MiniAppThemeScope(
              theme: miniTheme,
              child: Material(child: Center(child: child)),
            ),
          ),
        ),
      ),
    ),
  );
}

List<BoxShadow> _collectShadows(WidgetTester tester) {
  final shadows = <BoxShadow>[];
  for (final box in tester.widgetList<DecoratedBox>(find.byType(DecoratedBox))) {
    final dec = box.decoration;
    if (dec is ShapeDecoration && dec.shadows != null) {
      shadows.addAll(dec.shadows!);
    } else if (dec is BoxDecoration && dec.boxShadow != null) {
      shadows.addAll(dec.boxShadow!);
    }
  }
  return shadows;
}

ShapeDecoration? _findSuperellipseDecoration(WidgetTester tester) {
  for (final box in tester.widgetList<DecoratedBox>(find.byType(DecoratedBox))) {
    final dec = box.decoration;
    if (dec is ShapeDecoration &&
        dec.shape is RoundedSuperellipseBorder &&
        dec.color != null) {
      return dec;
    }
  }
  return null;
}

void _expectClampBlur(WidgetTester tester, {double? expectedSigma}) {
  final filterFinder = find.byType(BackdropFilter);
  expect(filterFinder, findsAtLeastNWidgets(1));
  final filter = tester.widget<BackdropFilter>(filterFinder.first).filter;
  expect(filter, isA<ui.ImageFilter>());
  final desc = filter.toString();
  expect(
    desc,
    contains('clamp'),
    reason: 'Expected BackdropFilter blur to use ui.TileMode.clamp, got: $desc',
  );
  if (expectedSigma != null) {
    expect(
      filter,
      equals(
        ui.ImageFilter.blur(
          sigmaX: expectedSigma,
          sigmaY: expectedSigma,
          tileMode: ui.TileMode.clamp,
        ),
      ),
    );
  }
}

class _ColorfulBackdrop extends StatelessWidget {
  const _ColorfulBackdrop({required this.isDark});
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: isDark
                  ? const [
                      Color(0xFF0E172A),
                      Color(0xFF1D2C56),
                      Color(0xFF3E1E5C),
                      Color(0xFF113540),
                    ]
                  : const [
                      Color(0xFFEAF3FF),
                      Color(0xFFFDE8F3),
                      Color(0xFFE6FFF6),
                      Color(0xFFFFF3DC),
                    ],
            ),
          ),
        ),
        Positioned(
          left: -28,
          top: -22,
          child: Container(
            width: 170,
            height: 170,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: isDark
                    ? const [Color(0xFF00D4FF), Color(0x0000D4FF)]
                    : const [Color(0xFF2B9CFF), Color(0x002B9CFF)],
              ),
            ),
          ),
        ),
        Positioned(
          left: 145,
          top: 6,
          child: Container(
            width: 155,
            height: 155,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: isDark
                    ? const [Color(0xFFFF4D8D), Color(0x00FF4D8D)]
                    : const [Color(0xFFFF5E8E), Color(0x00FF5E8E)],
              ),
            ),
          ),
        ),
        Positioned(
          right: 110,
          bottom: -30,
          child: Container(
            width: 180,
            height: 180,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: isDark
                    ? const [Color(0xFFFFB020), Color(0x00FFB020)]
                    : const [Color(0xFFFF9F1C), Color(0x00FF9F1C)],
              ),
            ),
          ),
        ),
        Positioned(
          right: -25,
          top: -15,
          child: Container(
            width: 165,
            height: 165,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: isDark
                    ? const [Color(0xFF2CE59B), Color(0x002CE59B)]
                    : const [Color(0xFF20C997), Color(0x0020C997)],
              ),
            ),
          ),
        ),
        Positioned.fill(
          child: CustomPaint(
            painter: _BackdropDetailPainter(isDark: isDark),
          ),
        ),
      ],
    );
  }
}

class _BackdropDetailPainter extends CustomPainter {
  const _BackdropDetailPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final palette = isDark
        ? const [
            Color(0x882CE59B),
            Color(0x8800C2FF),
            Color(0x88FF5B8A),
            Color(0x88FFB830),
            Color(0x88A07CFF),
          ]
        : const [
            Color(0x9918C48C),
            Color(0x99008CFF),
            Color(0x99FF447A),
            Color(0x99FF9A00),
            Color(0x997C4DFF),
          ];
    for (var i = 0; i < 10; i++) {
      final paint = Paint()
        ..color = palette[i % palette.length]
        ..strokeWidth = 6.0
        ..style = PaintingStyle.stroke;
      final x = (i / 9.0) * size.width;
      canvas.drawLine(
        Offset(x - 40, size.height + 10),
        Offset(x + 50, -10),
        paint,
      );
    }
    final dotPaint = Paint()..style = PaintingStyle.fill;
    for (var row = 0; row < 3; row++) {
      for (var col = 0; col < 10; col++) {
        dotPaint.color = palette[(row + col) % palette.length]
            .withValues(alpha: isDark ? 0.55 : 0.65);
        canvas.drawCircle(
          Offset(
            26 + col * (size.width - 52) / 9.0,
            22 + row * (size.height - 44) / 2.0,
          ),
          6.0 + (col % 3) * 2.5,
          dotPaint,
        );
      }
    }
    final barRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(24, size.height * 0.5 - 12, size.width - 48, 24),
      const Radius.circular(12),
    );
    canvas.drawRRect(
      barRect,
      Paint()
        ..shader = ui.Gradient.linear(
          barRect.outerRect.centerLeft,
          barRect.outerRect.centerRight,
          isDark
              ? const [
                  Color(0xDD00D4FF),
                  Color(0xDD7B61FF),
                  Color(0xDDFF4D8D),
                  Color(0xDDFFB020),
                ]
              : const [
                  Color(0xEE007AFF),
                  Color(0xEE5856D6),
                  Color(0xEEFF2D55),
                  Color(0xEEFF9500),
                ],
          const [0.0, 0.35, 0.7, 1.0],
        ),
    );
    final wavePaint = Paint()
      ..color = (isDark ? Colors.white : Colors.black).withValues(alpha: 0.14)
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    final path = Path();
    for (double x = 0; x <= size.width; x += 6) {
      final y = size.height * 0.5 + math.sin(x * 0.08) * 26;
      if (x == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    canvas.drawPath(path, wavePaint);
  }

  @override
  bool shouldRepaint(covariant _BackdropDetailPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

Widget _buildTierCard({
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required bool highContrast,
  required String rowLabel,
  required bool useFrostedExplicit,
}) {
  final isDark = brightness == Brightness.dark;
  final baseTokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = baseTokens.toMaterialTheme();
  final theme = baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamily: 'SFPro',
      fontFamilyFallback: const ['HiraginoSansGB'],
    ),
  );
  final effectiveTier = highContrast ? GrassBagGlassTier.solid : tier;
  final miniTheme = MiniAppThemeResolver.resolve(
    config: MiniAppThemeConfig(
      preset: highContrast
          ? MiniAppThemePreset.solidNative
          : (tier == GrassBagGlassTier.frosted
              ? MiniAppThemePreset.editorial
              : MiniAppThemePreset.liquidGlass),
      surfaceStyle: highContrast
          ? MiniAppSurfaceStyle.solid
          : (tier == GrassBagGlassTier.frosted
              ? MiniAppSurfaceStyle.frosted
              : MiniAppSurfaceStyle.liquidGlass),
      colorScheme: isDark
          ? MiniAppColorSchemePreference.dark
          : MiniAppColorSchemePreference.light,
    ),
    hostBrightness: brightness,
    hostTokens: baseTokens,
    hostGlassTier: effectiveTier,
    highContrast: highContrast,
    reduceTransparency: highContrast,
    solidTier: highContrast,
  );

  Widget makeCard(String title, String subtitle, Map<String, Object?> style) {
    final textColor = isDark ? Colors.white : const Color(0xFF0E1624);
    final subColor = isDark
        ? Colors.white.withValues(alpha: 0.78)
        : const Color(0xFF283447).withValues(alpha: 0.82);
    return Expanded(
      child: Builder(
        builder: (ctx) => ScriptingStyleModifier.apply(
          ctx,
          tier: effectiveTier,
          rawStyle: style,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontFamily: 'SFPro',
                  fontFamilyFallback: const ['HiraginoSansGB'],
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: textColor,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                subtitle,
                style: TextStyle(
                  fontFamily: 'SFPro',
                  fontFamilyFallback: const ['HiraginoSansGB'],
                  fontSize: 10.5,
                  fontWeight: FontWeight.w400,
                  color: subColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  return MediaQuery(
    data: MediaQueryData(
      size: const Size(520, 118),
      devicePixelRatio: 2.0,
      platformBrightness: brightness,
      highContrast: highContrast,
    ),
    child: Theme(
      data: theme,
      child: GlassAccessibilityScope(
        reduceTransparency: highContrast,
        child: GrassBagGlassTierScope(
          tier: effectiveTier,
          child: MiniAppThemeScope(
            theme: miniTheme,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: SizedBox(
                width: 520,
                height: 118,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _ColorfulBackdrop(isDark: isDark),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: (isDark ? Colors.black : Colors.white)
                                  .withValues(alpha: isDark ? 0.42 : 0.72),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              rowLabel,
                              style: TextStyle(
                                fontFamily: 'SFPro',
                                fontFamilyFallback: const ['HiraginoSansGB'],
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: isDark
                                    ? Colors.white
                                    : const Color(0xFF0E1624),
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Expanded(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                makeCard(
                                  '统一圆角 glass',
                                  'glassOpacity: 0.72 · elev: 16',
                                  const {
                                    'surfaceStyle': 'glass',
                                    'borderRadius': 18,
                                    'glassOpacity': 0.72,
                                    'elevation': 16,
                                    'paddingHorizontal': 14,
                                    'paddingVertical': 8,
                                  },
                                ),
                                const SizedBox(width: 14),
                                makeCard(
                                  useFrostedExplicit
                                      ? '显式 frosted'
                                      : '非等圆角 glass',
                                  useFrostedExplicit
                                      ? 'BackdropFilter · shadow: 0.5'
                                      : 'tl:22 br:22 · shadow: 0.5',
                                  useFrostedExplicit
                                      ? const {
                                          'surfaceStyle': 'frosted',
                                          'borderRadius': 18,
                                          'elevation': 16,
                                          'shadow': {
                                            'blurRadius': 20,
                                            'y': 8,
                                            'color': 'rgba(0,0,0,0.5)',
                                          },
                                          'paddingHorizontal': 14,
                                          'paddingVertical': 8,
                                        }
                                      : const {
                                          'surfaceStyle': 'glass',
                                          'borderRadius': {
                                            'topLeft': 22,
                                            'topRight': 6,
                                            'bottomLeft': 6,
                                            'bottomRight': 22,
                                          },
                                          'elevation': 16,
                                          'shadow': {
                                            'blurRadius': 20,
                                            'y': 8,
                                            'color': 'rgba(0,0,0,0.5)',
                                          },
                                          'paddingHorizontal': 14,
                                          'paddingVertical': 8,
                                        },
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
    ),
  );
}

Widget _buildColumnSnapshot({required String header}) {
  return RepaintBoundary(
    child: Container(
      width: 552,
      padding: const EdgeInsets.all(16),
      color: const Color(0xFFF3F5F9),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              header,
              style: const TextStyle(
                fontFamily: 'SFPro',
                fontFamilyFallback: ['HiraginoSansGB'],
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: Color(0xFF111827),
              ),
            ),
          ),
          _buildTierCard(
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            highContrast: false,
            rowLabel: '浅色 · Liquid（清透玻璃 + 非等圆角）',
            useFrostedExplicit: false,
          ),
          const SizedBox(height: 10),
          _buildTierCard(
            brightness: Brightness.light,
            tier: GrassBagGlassTier.frosted,
            highContrast: false,
            rowLabel: '浅色 · Frosted（稳重磨砂 + 可读性 tint）',
            useFrostedExplicit: true,
          ),
          const SizedBox(height: 10),
          _buildTierCard(
            brightness: Brightness.light,
            tier: GrassBagGlassTier.solid,
            highContrast: true,
            rowLabel: '浅色 · High Contrast（1.0px 实色无障碍）',
            useFrostedExplicit: false,
          ),
          const SizedBox(height: 14),
          _buildTierCard(
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            highContrast: false,
            rowLabel: '深色 · Liquid（清透玻璃 + 零脏阴影）',
            useFrostedExplicit: false,
          ),
          const SizedBox(height: 10),
          _buildTierCard(
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.frosted,
            highContrast: false,
            rowLabel: '深色 · Frosted（磨砂雾面 + 零脏阴影）',
            useFrostedExplicit: true,
          ),
          const SizedBox(height: 10),
          _buildTierCard(
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.solid,
            highContrast: true,
            rowLabel: '深色 · High Contrast（1.0px 实色无障碍）',
            useFrostedExplicit: false,
          ),
        ],
      ),
    ),
  );
}

void main() {
  setUpAll(() async {
    await _loadRealFontsIfAvailable();
  });

  group('ScriptingStyleModifier R35 liquid glass polish', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final isDark = brightness == Brightness.dark;
      final label = isDark ? 'dark' : 'light';

      testWidgets('liquid uniform glass forces clearGlass: true ($label)',
          (tester) async {
        await tester.pumpWidget(
          _wrapHost(
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            child: Builder(
              builder: (ctx) => ScriptingStyleModifier.apply(
                ctx,
                tier: GrassBagGlassTier.liquid,
                rawStyle: const {
                  'surfaceStyle': 'glass',
                  'borderRadius': 20,
                  'glassOpacity': 0.72,
                  'elevation': 16,
                  'padding': 12,
                },
                child: const Text('清透玻璃'),
              ),
            ),
          ),
        );
        await tester.pump();
        final glass = tester.widget<GrassBagGlass>(find.byType(GrassBagGlass));
        expect(glass.tier, GrassBagGlassTier.liquid);
        expect(glass.clearGlass, isTrue);
        expect(glass.elevated, isFalse);
        expect(glass.tintColor, isNull);
        expect(glass.clipBehavior, Clip.antiAlias);
      });

      testWidgets(
          'liquid non-uniform glass uses TileMode.clamp, hairline rim, and shadow policy ($label)',
          (tester) async {
        await tester.pumpWidget(
          _wrapHost(
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            child: Builder(
              builder: (ctx) => ScriptingStyleModifier.apply(
                ctx,
                tier: GrassBagGlassTier.liquid,
                rawStyle: const {
                  'surfaceStyle': 'glass',
                  'borderRadius': {
                    'topLeft': 22,
                    'topRight': 6,
                    'bottomLeft': 6,
                    'bottomRight': 22,
                  },
                  'elevation': 16,
                  'shadow': {
                    'blurRadius': 20,
                    'y': 8,
                    'color': 'rgba(0,0,0,0.5)',
                  },
                  'padding': 12,
                },
                child: const Text('非等圆角玻璃'),
              ),
            ),
          ),
        );
        await tester.pump();
        _expectClampBlur(tester);

        final dec = _findSuperellipseDecoration(tester);
        expect(dec, isNotNull);
        final border = (dec!.shape as RoundedSuperellipseBorder).side;
        expect(border.width, 0.5);
        expect(
          border.color,
          isDark
              ? Colors.white.withValues(alpha: 0.16)
              : Colors.white.withValues(alpha: 0.72),
        );
        expect(
          dec.color!.a,
          closeTo(isDark ? 0.38 : 0.48, 0.005),
        );

        final shadows = _collectShadows(tester);
        if (isDark) {
          expect(shadows, isEmpty);
        } else {
          expect(shadows, isNotEmpty);
          for (final s in shadows) {
            expect(s.color.a, lessThanOrEqualTo(0.120001));
          }
          expect(find.byType(ClipPath), findsOneWidget);
        }
      });

      testWidgets(
          'frosted tier unifies glass and frosted modes with TileMode.clamp ($label)',
          (tester) async {
        await tester.pumpWidget(
          _wrapHost(
            brightness: brightness,
            tier: GrassBagGlassTier.frosted,
            child: Builder(
              builder: (ctx) => ScriptingStyleModifier.apply(
                ctx,
                tier: GrassBagGlassTier.frosted,
                rawStyle: const {
                  'surfaceStyle': 'glass',
                  'borderRadius': 18,
                  'elevation': 12,
                  'padding': 12,
                },
                child: const Text('磨砂统一'),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(GrassBagGlass), findsNothing);
        _expectClampBlur(tester, expectedSigma: isDark ? 20.0 : 18.0);

        final dec = _findSuperellipseDecoration(tester);
        expect(dec, isNotNull);
        final border = (dec!.shape as RoundedSuperellipseBorder).side;
        expect(border.width, 0.5);
        expect(
          border.color,
          isDark
              ? Colors.white.withValues(alpha: 0.12)
              : Colors.black.withValues(alpha: 0.07),
        );
        expect(
          dec.color!.a,
          closeTo(isDark ? 0.68 : 0.78, 0.005),
        );

        final shadows = _collectShadows(tester);
        if (isDark) {
          expect(shadows, isEmpty);
        } else {
          expect(shadows, isNotEmpty);
          for (final s in shadows) {
            expect(s.color.a, lessThanOrEqualTo(0.120001));
          }
        }
      });

      testWidgets('highContrast degrades to solid 1.0px border and zero shadow ($label)',
          (tester) async {
        late Color expectedBorder;
        late Color expectedFill;
        await tester.pumpWidget(
          _wrapHost(
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            highContrast: true,
            child: Builder(
              builder: (ctx) {
                final style = GrassBagIos27Style.of(ctx);
                expectedBorder = style.borderStrong;
                expectedFill = style.surfaceSolid;
                return ScriptingStyleModifier.apply(
                  ctx,
                  tier: GrassBagGlassTier.liquid,
                  rawStyle: const {
                    'surfaceStyle': 'glass',
                    'borderRadius': 18,
                    'elevation': 20,
                    'shadow': {
                      'blurRadius': 24,
                      'y': 10,
                      'color': 'rgba(0,0,0,0.8)',
                    },
                    'padding': 12,
                  },
                  child: const Text('高对比度'),
                );
              },
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(GrassBagGlass), findsNothing);
        expect(find.byType(BackdropFilter), findsNothing);
        final dec = _findSuperellipseDecoration(tester);
        expect(dec, isNotNull);
        expect(dec!.color, expectedFill);
        final border = (dec.shape as RoundedSuperellipseBorder).side;
        expect(border.width, 1.0);
        expect(border.color, expectedBorder);
        expect(_collectShadows(tester), isEmpty);
      });

      testWidgets(
          'reduceTransparency and solid tier eliminate blur and shadows ($label)',
          (tester) async {
        for (final mode in ['rt', 'solid']) {
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              tier: mode == 'solid'
                  ? GrassBagGlassTier.solid
                  : GrassBagGlassTier.liquid,
              reduceTransparency: mode == 'rt',
              child: Builder(
                builder: (ctx) => ScriptingStyleModifier.apply(
                  ctx,
                  tier: mode == 'solid'
                      ? GrassBagGlassTier.solid
                      : GrassBagGlassTier.liquid,
                  rawStyle: const {
                    'surfaceStyle': 'frosted',
                    'borderRadius': 16,
                    'elevation': 18,
                    'shadow': 'lg',
                    'padding': 12,
                  },
                  child: Text('降级-$mode'),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.byType(GrassBagGlass), findsNothing);
          expect(find.byType(BackdropFilter), findsNothing);
          expect(_collectShadows(tester), isEmpty);
        }
      });
    }

    testWidgets('parse zeroes shadows in dark/HC/RT/solid and clamps light <= 0.12',
        (tester) async {
      late ScriptingStyleSpec? lightElev;
      late ScriptingStyleSpec? lightCustom;
      late ScriptingStyleSpec? lightSolidTier;
      late ScriptingStyleSpec? darkElev;
      late ScriptingStyleSpec? hcElev;

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          tier: GrassBagGlassTier.liquid,
          child: Builder(
            builder: (ctx) {
              final tokens = GrassBagTokens.of(ctx);
              final lightStyle = GrassBagIos27Style.of(ctx);
              lightElev = ScriptingStyleModifier.parse(
                const {'elevation': 24},
                iosStyle: lightStyle,
                tokens: tokens,
                tier: GrassBagGlassTier.liquid,
              );
              lightCustom = ScriptingStyleModifier.parse(
                const {
                  'shadow': {
                    'blurRadius': 18,
                    'y': 6,
                    'color': 'rgba(0,0,0,0.9)',
                  },
                },
                iosStyle: lightStyle,
                tokens: tokens,
                tier: GrassBagGlassTier.liquid,
              );
              lightSolidTier = ScriptingStyleModifier.parse(
                const {'elevation': 12, 'shadow': 'lg'},
                iosStyle: lightStyle,
                tokens: tokens,
                tier: GrassBagGlassTier.solid,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await tester.pump();

      expect(lightElev?.shadows, isNotNull);
      for (final s in lightElev!.shadows!) {
        expect(s.color.a, lessThanOrEqualTo(0.120001));
      }
      expect(lightCustom?.shadows, isNotNull);
      expect(lightCustom!.shadows!.first.color.a, closeTo(0.12, 0.001));
      expect(lightSolidTier?.shadows, isNull);

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.liquid,
          child: Builder(
            builder: (ctx) {
              darkElev = ScriptingStyleModifier.parse(
                const {'elevation': 16, 'shadow': 'lg'},
                iosStyle: GrassBagIos27Style.of(ctx),
                tokens: GrassBagTokens.of(ctx),
                tier: GrassBagGlassTier.liquid,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await tester.pump();
      expect(darkElev?.shadows, isNull);

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
          child: Builder(
            builder: (ctx) {
              hcElev = ScriptingStyleModifier.parse(
                const {'elevation': 16, 'shadow': true},
                iosStyle: GrassBagIos27Style.of(ctx),
                tokens: GrassBagTokens.of(ctx),
                tier: GrassBagGlassTier.liquid,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await tester.pump();
      expect(hcElev?.shadows, isNull);
    });

    testWidgets('preserves explicit borderColor and borderWidth overrides',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.liquid,
          child: Builder(
            builder: (ctx) => ScriptingStyleModifier.apply(
              ctx,
              tier: GrassBagGlassTier.liquid,
              rawStyle: const {
                'surfaceStyle': 'glass',
                'borderRadius': 18,
                'borderColor': '#34C759',
                'borderWidth': 1.5,
                'padding': 12,
              },
              child: const Text('自定义边框'),
            ),
          ),
        ),
      );
      await tester.pump();
      _expectClampBlur(tester);
      final dec = _findSuperellipseDecoration(tester);
      expect(dec, isNotNull);
      final border = (dec!.shape as RoundedSuperellipseBorder).side;
      expect(border.width, 1.5);
      expect(border.color, const Color(0xFF34C759));
    });

    testWidgets('captures 2x comparison snapshot when GRASSBAG_CAPTURE_OUT is set',
        (tester) async {
      final outPath = Platform.environment['GRASSBAG_CAPTURE_OUT'];
      if (outPath == null || outPath.isEmpty) return;

      final header =
          Platform.environment['GRASSBAG_CAPTURE_HEADER'] ?? '改后 (R35-B1)';
      final key = GlobalKey();
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(552, 860);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Material(
            color: const Color(0xFFF3F5F9),
            child: SingleChildScrollView(
              child: RepaintBoundary(
                key: key,
                child: _buildColumnSnapshot(header: header),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await boundary.toImage(pixelRatio: 2.0);
        final byteData =
            await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        if (byteData != null) {
          final file = File(outPath);
          file.parent.createSync(recursive: true);
          await file.writeAsBytes(
            byteData.buffer.asUint8List(),
            flush: true,
          );
        }
      });
      expect(tester.takeException(), isNull);
    });
  });
}
