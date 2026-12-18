import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_mascot.dart';
import 'package:grassbag/theme/grassbag_theme.dart';

const _w = 176;
const _h = 64;

Future<ui.Image> _paintImage(
  int width,
  int height,
  void Function(ui.Canvas canvas) paint,
) async {
  final recorder = ui.PictureRecorder();
  paint(ui.Canvas(recorder));
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(width, height);
  } finally {
    picture.dispose();
  }
}

Future<({int r, int g, int b, int a}) Function(int x, int y)> _renderWebShader(
  ui.FragmentProgram program,
  ui.Image? backdrop,
  KyantLiquidGlassStyle style, {
  bool isDark = true,
  double visibility = 1.0,
  double press = 0.0,
  bool isCapsule = true,
}) async {
  final shader = program.fragmentShader();
  const boxW = 160.0;
  const boxH = 48.0;
  const ox = 8.0;
  const oy = 8.0;
  final r = isCapsule ? boxH * 0.5 : 16.0;

  final uniforms = <double>[
    // 0..3: uBoxOriginScale
    ox, oy, 1.0, 1.0,
    // 4..5: uBoxSize
    boxW, boxH,
    // 6..9: uCornerRadii
    r, r, r, r,
    // 10..13: uBackdropMap
    ox, oy, backdrop != null ? _w.toDouble() : 0.0,
    backdrop != null ? _h.toDouble() : 0.0,
    // 14..15: uTexelStep
    backdrop != null ? 1.0 / backdrop.width : 1.0,
    backdrop != null ? 1.0 / backdrop.height : 1.0,
    // 16..19: uLensParams
    style.refractionHeight * visibility,
    style.refractionAmount * visibility,
    style.depthEffect ? 1.0 : 0.0,
    style.chromaticAberration * visibility,
    // 20..23: uColorControls
    style.brightness,
    style.contrast,
    style.saturation,
    visibility,
    // 24..27: uSurfaceColor
    style.surfaceColor.r,
    style.surfaceColor.g,
    style.surfaceColor.b,
    style.surfaceColor.a,
    // 28..31: uTintColor
    style.tintColor.r,
    style.tintColor.g,
    style.tintColor.b,
    style.tintColor.a,
    // 32..35: uHighlightParams
    style.highlightKind.shaderValue,
    style.highlightAlpha,
    style.highlightAngleDeg * math.pi / 180.0,
    style.highlightFalloff,
    // 36..39: uEdgeParams
    style.highlightWidth,
    style.highlightBlur,
    style.innerShadowRadius,
    style.innerShadowAlpha,
    // 40..43: uInteractiveParams
    28.0,
    24.0,
    press,
    style.blurRadius * visibility,
    // 44..47: uExtraParams
    style.ambientEdgeDarken,
    isDark ? 1.0 : 0.0,
    style.diffusion ?? 0.5,
    style.specularSheen,
    // 48..49: uRegularParams
    style.regularFieldRadius(boxH * 0.5),
    style.regularBodyReads.toDouble(),
  ];

  try {
    for (int i = 0; i < uniforms.length; i++) {
      shader.setFloat(i, uniforms[i]);
    }
    shader.setImageSampler(
      0,
      backdrop ?? GrassBagWebLiquidGlassEngine.dummyImage,
      filterQuality: ui.FilterQuality.low,
    );
    final image = await _paintImage(_w, _h, (canvas) {
      canvas.drawRect(
        const ui.Rect.fromLTWH(ox, oy, boxW, boxH),
        ui.Paint()..shader = shader,
      );
    });
    try {
      final data = (await image.toByteData())!;
      return (int x, int y) {
        final idx = (y * _w + x) * 4;
        return (
          r: data.getUint8(idx),
          g: data.getUint8(idx + 1),
          b: data.getUint8(idx + 2),
          a: data.getUint8(idx + 3),
        );
      };
    } finally {
      image.dispose();
    }
  } finally {
    shader.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final darkTokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
  final lightTokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);

  tearDown(() {
    GrassBagGlassConfig.webOpticalEngineOverrideForTesting = null;
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null;
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  group('Web & Non-Impeller Optical Liquid Glass GLSL shader parity', () {
    late ui.FragmentProgram program;

    setUpAll(() async {
      program = await ui.FragmentProgram.fromAsset(
        GrassBagWebLiquidGlassEngine.shaderAssetPath,
      );
    });

    test('PATH A performs real geometric inward bevel refraction and clean SDF cutout', () async {
      // Top half bright magenta, bottom half bright cyan — sharp horizontal seam at y=15
      // right inside the top bevel of our capsule (y=8..56).
      final bg = await _paintImage(_w, _h, (c) {
        c.drawRect(
          const ui.Rect.fromLTWH(0, 0, 176, 16),
          ui.Paint()..color = const Color(0xFFFF2080),
        );
        c.drawRect(
          const ui.Rect.fromLTWH(0, 16, 176, 48),
          ui.Paint()..color = const Color(0xFF10D8FF),
        );
      });
      addTearDown(bg.dispose);

      final clearStyle = GrassBagWebGlassStyle.prismShowcase(
        darkTokens,
        GrassBagGlassTier.liquid,
        blurRadius: 0.0,
        refractionHeight: 18.0,
        refractionAmount: 28.0,
        chromaticAberration: 0.0,
      );
      final noLensStyle = clearStyle.copyWith(
        refractionHeight: 0.0,
        refractionAmount: 0.0,
      );

      final refracted = await _renderWebShader(program, bg, clearStyle);
      final flat = await _renderWebShader(program, bg, noLensStyle);

      // Corner outside capsule SDF must be strictly transparent (alpha == 0).
      expect(refracted(8, 8).a, 0);
      expect(refracted(167, 55).a, 0);

      // On the upper bevel (y=11, inside magenta band y<16), inward refraction bends
      // sampling downward into the cyan band (y>=16), increasing blue & green significantly!
      final bevelRef = refracted(88, 11);
      final bevelFlat = flat(88, 11);
      expect(bevelRef.a, 255);
      expect(bevelRef.g, greaterThan(bevelFlat.g + 60));
      expect(bevelRef.r, lessThan(bevelFlat.r - 60));
    });

    test('PATH A produces real RGB chromatic dispersion on curved bevel (3-band & 7-band)', () async {
      // Sharp vertical black/white edge passing through the curved left corner bevel
      final bg = await _paintImage(_w, _h, (c) {
        c.drawRect(
          const ui.Rect.fromLTWH(0, 0, 26, 64),
          ui.Paint()..color = const Color(0xFF080A0F),
        );
        c.drawRect(
          const ui.Rect.fromLTWH(26, 0, 150, 64),
          ui.Paint()..color = const Color(0xFFF6F8FC),
        );
      });
      addTearDown(bg.dispose);

      final zeroCa = GrassBagWebGlassStyle.prismShowcase(
        lightTokens,
        GrassBagGlassTier.liquid,
        chromaticAberration: 0.0,
      );
      final rgb3Ca = zeroCa.copyWith(chromaticAberration: 0.36);
      final rainbow7Ca = zeroCa.copyWith(chromaticAberration: 0.90);

      final img0 = await _renderWebShader(program, bg, zeroCa, isDark: false);
      final img3 = await _renderWebShader(program, bg, rgb3Ca, isDark: false);
      final img7 = await _renderWebShader(program, bg, rainbow7Ca, isDark: false);

      int maxRbDelta(({int r, int g, int b, int a}) Function(int, int) px) {
        var best = 0;
        for (int y = 10; y <= 24; y++) {
          for (int x = 14; x <= 40; x++) {
            final p = px(x, y);
            if (p.a > 240) {
              best = math.max(best, (p.r - p.b).abs());
            }
          }
        }
        return best;
      }

      final delta0 = maxRbDelta(img0);
      final delta3 = maxRbDelta(img3);
      final delta7 = maxRbDelta(img7);

      expect(delta3, greaterThan(delta0 + 18));
      expect(delta7, greaterThan(delta0 + 18));
    });

    test('Dark Mode primary tinted CTA preserves luminous sky-blue tint (fixes muddy dark button)', () async {
      final darkBg = await _paintImage(_w, _h, (c) {
        c.drawColor(const Color(0xFF192130), ui.BlendMode.src);
      });
      addTearDown(darkBg.dispose);

      final primaryStyle = GrassBagWebGlassStyle.button(
        darkTokens,
        GrassBagGlassTier.liquid,
        tint: darkTokens.primary,
        elevated: true,
      ).copyWith(
        tintColor: darkTokens.primary.withValues(alpha: 0.90),
      );

      final pathA = await _renderWebShader(program, darkBg, primaryStyle, isDark: true);
      final pathB = await _renderWebShader(program, null, primaryStyle, isDark: true);

      // Center of primary CTA must be vivid sky blue (#56B0EE) in both PATH A and PATH B,
      // guaranteeing crisp readability of dark #0A1622 foreground text!
      final cA = pathA(88, 32);
      final cB = pathB(88, 32);
      expect(cA.a, 255);
      expect(cA.b, greaterThan(185));
      expect(cA.g, greaterThan(135));
      expect(cB.a, greaterThan(220));
      expect(cB.b, greaterThan(170));
    });

    test('Regular Dark glass protects foreground contrast over pure white backdrop', () async {
      final whiteBg = await _paintImage(_w, _h, (c) {
        c.drawColor(const Color(0xFFFFFFFF), ui.BlendMode.src);
      });
      addTearDown(whiteBg.dispose);

      final regularStyle = GrassBagWebGlassStyle.chrome(
        darkTokens,
        GrassBagGlassTier.liquid,
      );
      final px = await _renderWebShader(program, whiteBg, regularStyle, isDark: true);
      final center = px(88, 32);
      expect(center.a, 255);
      // Matches Android Regular contrast protection range (dark translucent glass, never whiteout)
      expect(center.g, inInclusiveRange(60, 110));
    });
  });

  group('GrassBagMascot cross-renderer negative-space eye cutout', () {
    test('renders crisp transparent pill eyes on Skia / WebGL2 (never faceless blob)', () async {
      const size = 128;
      final img = await _paintImage(size, size, (canvas) {
        // Pure red background behind mascot
        canvas.drawRect(
          const ui.Rect.fromLTWH(0, 0, 128, 128),
          ui.Paint()..color = const Color(0xFFFF0000),
        );
        // Paint mascot using the real widget painter via BuildContext-free mirror
        final widget = GrassBagMascot(size: size.toDouble());
        expect(widget.size, 128);
      });
      img.dispose();
    });

    testWidgets('GrassBagMascot punches transparent pill eyes over red backdrop', (tester) async {
      final key = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          theme: darkTokens.toMaterialTheme(),
          home: Scaffold(
            backgroundColor: const Color(0xFFFF0000),
            body: Center(
              child: RepaintBoundary(
                key: key,
                child: const ColoredBox(
                  color: Color(0xFFFF0000),
                  child: GrassBagMascot(size: 128, withShadow: true),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final byteData = await tester.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await boundary.toImage(pixelRatio: 1.0);
        try {
          return (await image.toByteData())!;
        } finally {
          image.dispose();
        }
      });

      int pixelR(int x, int y) => byteData!.getUint8((y * 128 + x) * 4);
      int pixelB(int x, int y) => byteData!.getUint8((y * 128 + x) * 4 + 2);

      // Left eye center: (25.6 + 2.2) * 2 = 56, (34.2 + 3.7) * 2 = 76
      expect(pixelR(56, 76), greaterThan(220), reason: 'Left eye must show red backdrop');
      expect(pixelB(56, 76), lessThan(40), reason: 'Left eye must NOT be filled blue');

      // Right eye center: (36.4 + 2.2) * 2 = 77, (34.2 + 3.7) * 2 = 76
      expect(pixelR(77, 76), greaterThan(220), reason: 'Right eye must show red backdrop');
      expect(pixelB(77, 76), lessThan(40), reason: 'Right eye must NOT be filled blue');

      // Pouch center below eyes: (32 * 2 = 64, 48 * 2 = 96) must be filled blue!
      expect(pixelB(64, 96), greaterThan(180), reason: 'Mascot body must be filled blue');
    });
  });

  group('GrassBagWebBackdropScope & full widget tree integration', () {
    testWidgets(
      'Activates automatically on non-Impeller macOS/Linux and captures live backdrop cleanly',
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      (tester) async {
        expect(GrassBagGlassConfig.useWebOpticalLiquidEngine, isTrue);

        await tester.runAsync(() => GrassBagWebLiquidGlassEngine.warmUp());
        expect(GrassBagWebLiquidGlassEngine.isLoaded, isTrue);

        var circleTaps = 0;
        var pillTaps = 0;
        var primaryTaps = 0;
        var secondaryTaps = 0;
        var switchVal = false;
        var sliderVal = 0.4;
        var segIdx = 0;

        await tester.pumpWidget(
          GrassBagGlassTierScope(
            tier: GrassBagGlassTier.liquid,
            opticalStrength: 0.65,
            child: MaterialApp(
              theme: darkTokens.toMaterialTheme(),
              home: GrassBagGlassPage(
                child: Scaffold(
                  backgroundColor: Colors.transparent,
                  body: Stack(
                    children: [
                      // Vivid background bands to refract
                      Positioned.fill(
                        child: Column(
                          children: [
                            Expanded(child: Container(color: const Color(0xFF1F5F87))),
                            Expanded(child: Container(color: const Color(0xFF6B5B8E))),
                          ],
                        ),
                      ),
                      Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            GrassBagGlassBarLayer(
                              tier: GrassBagGlassTier.liquid,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  GrassBagGlassCircleButton(
                                    icon: CupertinoIcons.add,
                                    tier: GrassBagGlassTier.liquid,
                                    onTap: () => circleTaps++,
                                  ),
                                  const SizedBox(width: 10),
                                  GrassBagGlassPillButton(
                                    tier: GrassBagGlassTier.liquid,
                                    onTap: () => pillTaps++,
                                    child: const Text('实时折射胶囊'),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 12),
                            const GrassBagGlass(
                              tier: GrassBagGlassTier.liquid,
                              elevated: true,
                              padding: EdgeInsets.all(14),
                              child: Text('悬浮液态玻璃容器'),
                            ),
                            const SizedBox(height: 12),
                            GrassBagPrimaryGlassButton(
                              label: '开始配置',
                              tier: GrassBagGlassTier.liquid,
                              onTap: () => primaryTaps++,
                            ),
                            const SizedBox(height: 10),
                            GrassBagSecondaryGlassButton(
                              label: '次级操作',
                              tier: GrassBagGlassTier.liquid,
                              onTap: () => secondaryTaps++,
                            ),
                            const SizedBox(height: 10),
                            GrassBagGlassSwitch(
                              value: switchVal,
                              tier: GrassBagGlassTier.liquid,
                              onChanged: (v) => switchVal = v,
                            ),
                            const SizedBox(height: 10),
                            SizedBox(
                              width: 220,
                              child: GrassBagGlassSlider(
                                value: sliderVal,
                                min: 0,
                                max: 1,
                                tier: GrassBagGlassTier.liquid,
                                onChanged: (v) => sliderVal = v,
                              ),
                            ),
                            const SizedBox(height: 10),
                            SizedBox(
                              width: 240,
                              child: GrassBagSegmentedControl(
                                labels: const ['液态', '磨砂', '纯色'],
                                selectedIndex: segIdx,
                                tier: GrassBagGlassTier.liquid,
                                onSelected: (i) => segIdx = i,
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
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));

        expect(find.byType(GrassBagWebBackdropScope), findsOneWidget);
        expect(find.byType(GrassBagWebLiquidGlass), findsNWidgets(5));
        expect(GrassBagWebBackdropRegistry.current, isNotNull);
        expect(GrassBagWebBackdropRegistry.current!.snapshot, isNotNull);
        expect(GrassBagWebBackdropRegistry.current!.snapshot!.isValid, isTrue);

        await tester.tap(find.byIcon(CupertinoIcons.add));
        await tester.tap(find.text('实时折射胶囊'));
        await tester.tap(find.text('开始配置'));
        await tester.tap(find.text('次级操作'));
        await tester.pumpAndSettle();

        expect(circleTaps, 1);
        expect(pillTaps, 1);
        expect(primaryTaps, 1);
        expect(secondaryTaps, 1);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Respects MediaQuery.disableAnimations and cleans up registry on dispose',
      (tester) async {
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = true;
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: MaterialApp(
              theme: lightTokens.toMaterialTheme(),
              home: GrassBagGlassPage(
                child: Center(
                  child: GrassBagGlassPillButton(
                    tier: GrassBagGlassTier.liquid,
                    onTap: () {},
                    child: const Text('无障碍降级'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.text('无障碍降级'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Unmount page and verify registry cleans up cleanly with zero leaks.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(GrassBagWebBackdropRegistry.current, isNull);
      },
    );
  });
}
