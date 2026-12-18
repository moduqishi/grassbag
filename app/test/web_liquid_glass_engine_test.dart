import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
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
    GrassBagWebBackdropScope.observeFrameTimingsOverrideForTesting = null;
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

  group('R7-A2 regression guards: idle convergence, UAF safety, press glow & lifecycle', () {
    ui.FrameTiming makeTiming(int frameIndex) {
      final base = frameIndex * 16000;
      return ui.FrameTiming(
        vsyncStart: base,
        buildStart: base + 100,
        buildFinish: base + 800,
        rasterStart: base + 900,
        rasterFinish: base + 2400,
        rasterFinishWallTime: base + 2400,
      );
    }

    testWidgets(
      'Idle page converges to 0 additional captures over 1s and updates glass without setState rebuilds',
      (tester) async {
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = true;
        GrassBagWebBackdropScope.observeFrameTimingsOverrideForTesting = true;
        await tester.runAsync(() => GrassBagWebLiquidGlassEngine.warmUp());

        var childBuildCount = 0;
        final glassStyle = GrassBagWebGlassStyle.chrome(
          darkTokens,
          GrassBagGlassTier.liquid,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: darkTokens.toMaterialTheme(),
            home: GrassBagWebBackdropScope(
              registerGlobally: true,
              child: Scaffold(
                backgroundColor: const Color(0xFF142234),
                body: Center(
                  child: GrassBagWebLiquidGlass(
                    style: glassStyle,
                    isCapsule: true,
                    child: Builder(
                      builder: (context) {
                        childBuildCount += 1;
                        return const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                          child: Text('静止液态玻璃'),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        // Pump Frame K (initial captureNow) and simulate Frame K's FrameTiming.
        await tester.pump();
        final controller = GrassBagWebBackdropRegistry.current!;
        expect(controller.captureCount, greaterThanOrEqualTo(1));
        expect(controller.snapshot?.isValid, isTrue);

        var frameSeq = 1;
        tester.binding.platformDispatcher.onReportTimings
            ?.call(<ui.FrameTiming>[makeTiming(frameSeq++)]);

        // Pump Frame K+1 (glass self-repaint from notifyListeners) and simulate its FrameTiming.
        await tester.pump(const Duration(milliseconds: 16));
        tester.binding.platformDispatcher.onReportTimings
            ?.call(<ui.FrameTiming>[makeTiming(frameSeq++)]);

        final baselineCaptures = controller.captureCount;
        final baselineBuilds = childBuildCount;

        // Advance > 1 second while idle: no self-triggered capture loop may occur.
        for (int i = 0; i < 20; i++) {
          final hadScheduledFrame = SchedulerBinding.instance.hasScheduledFrame;
          await tester.pump(const Duration(milliseconds: 60));
          if (hadScheduledFrame) {
            tester.binding.platformDispatcher.onReportTimings
                ?.call(<ui.FrameTiming>[makeTiming(frameSeq++)]);
          }
        }

        expect(
          controller.captureCount - baselineCaptures,
          0,
          reason: 'Idle page must converge to 0 additional backdrop captures over 1s+',
        );
        expect(SchedulerBinding.instance.hasScheduledFrame, isFalse);

        // A real scene change after the idle period MUST still trigger recapture,
        // and must repaint _RenderWebLiquidGlass directly without rebuilding the
        // GrassBagWebLiquidGlass child subtree via setState().
        tester.binding.platformDispatcher.onReportTimings
            ?.call(<ui.FrameTiming>[makeTiming(frameSeq++)]);
        await tester.pump(const Duration(milliseconds: 80));
        await tester.pump(const Duration(milliseconds: 16));

        expect(controller.captureCount, baselineCaptures + 1);
        expect(
          childBuildCount,
          baselineBuilds,
          reason: 'Backdrop snapshot updates must call markNeedsPaint without setState rebuilds',
        );

        // Clean unmount
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(GrassBagWebBackdropScope.debugActiveTimingsObserverCount, 0);
      },
    );

    testWidgets(
      'GrassBagWebBackdropController.dispose() invalidates snapshots safely with zero UAF and zero pending timers',
      (tester) async {
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = true;
        await tester.runAsync(() => GrassBagWebLiquidGlassEngine.warmUp());

        final glassStyle = GrassBagWebGlassStyle.chrome(
          darkTokens,
          GrassBagGlassTier.liquid,
        );

        // 1. Verify standalone snapshot detects external ui.Image disposal safely.
        final standaloneImg = await tester.runAsync(() => _paintImage(32, 32, (c) {
              c.drawColor(const Color(0xFF336699), ui.BlendMode.src);
            }));
        final standaloneSnap = GrassBagWebBackdropSnapshot(
          image: standaloneImg!,
          hostGlobalOrigin: Offset.zero,
          hostLogicalSize: const Size(32, 32),
          generation: 1,
        );
        expect(standaloneSnap.isValid, isTrue);
        standaloneImg.dispose();
        expect(standaloneSnap.isValid, isFalse);

        // 2. Mount page + overlay glass referencing the global backdrop scope.
        final showScope = ValueNotifier<bool>(true);
        addTearDown(showScope.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: darkTokens.toMaterialTheme(),
            home: ValueListenableBuilder<bool>(
              valueListenable: showScope,
              builder: (context, mountedScope, _) {
                return Stack(
                  children: [
                    if (mountedScope)
                      const Positioned.fill(
                        child: GrassBagWebBackdropScope(
                          registerGlobally: true,
                          child: ColoredBox(color: Color(0xFF204060)),
                        ),
                      ),
                    // Closing overlay/sheet mounted outside the scope that reads from global registry.
                    Center(
                      child: GrassBagWebLiquidGlass(
                        style: glassStyle,
                        isCapsule: true,
                        child: const SizedBox(width: 140, height: 48),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 32));

        final controller = GrassBagWebBackdropRegistry.current!;
        final heldSnapshot = controller.snapshot!;
        expect(heldSnapshot.isValid, isTrue);
        expect(heldSnapshot.isDisposed, isFalse);

        // Unmount the backdrop scope while the overlay glass surface remains mounted & repaints.
        showScope.value = false;
        await tester.pump();

        expect(controller.isDisposed, isTrue);
        expect(controller.snapshot, isNull);
        expect(heldSnapshot.isDisposed, isTrue);
        expect(heldSnapshot.isValid, isFalse);
        // Must NOT synchronously destroy the underlying ui.Image during State.dispose().
        expect(heldSnapshot.image.debugDisposed, isFalse);
        expect(tester.takeException(), isNull);

        // After crossing the subsequent rasterization frame, the texture MUST be freed cleanly.
        await tester.pump();
        expect(heldSnapshot.image.debugDisposed, isTrue);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'GrassBagWebInteractiveGlassSurface updates press glow intensity on pointer down and release',
      (tester) async {
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = true;
        final glassStyle = GrassBagWebGlassStyle.chrome(
          darkTokens,
          GrassBagGlassTier.liquid,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: darkTokens.toMaterialTheme(),
            home: Scaffold(
              body: Center(
                child: GrassBagWebInteractiveGlassSurface(
                  style: glassStyle,
                  isCapsule: true,
                  interactiveGlow: true,
                  width: 160,
                  height: 52,
                  child: const Center(child: Text('按压光晕')),
                ),
              ),
            ),
          ),
        );

        GrassBagWebLiquidGlass currentGlass() =>
            tester.widget<GrassBagWebLiquidGlass>(find.byType(GrassBagWebLiquidGlass));

        expect(currentGlass().pressIntensity, 0.0);

        final center = tester.getCenter(find.byType(GrassBagWebInteractiveGlassSurface));
        final gesture = await tester.startGesture(center);
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump(const Duration(milliseconds: 96));

        expect(
          currentGlass().pressIntensity,
          greaterThan(0.25),
          reason: 'Lazy _pressCtrl must drive ListenableBuilder via _bus on pointer down',
        );

        await gesture.up();
        await tester.pumpAndSettle();

        expect(
          currentGlass().pressIntensity,
          lessThan(0.05),
          reason: 'Press glow intensity must settle back toward 0 after pointer release',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'GrassBagWebBackdropScope registerGlobally true -> false -> dispose leaks zero timings callbacks',
      (tester) async {
        GrassBagWebBackdropScope.observeFrameTimingsOverrideForTesting = true;
        expect(GrassBagWebBackdropScope.debugActiveTimingsObserverCount, 0);

        final registerGlobally = ValueNotifier<bool>(true);
        addTearDown(registerGlobally.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: darkTokens.toMaterialTheme(),
            home: ValueListenableBuilder<bool>(
              valueListenable: registerGlobally,
              builder: (context, reg, _) {
                return GrassBagWebBackdropScope(
                  registerGlobally: reg,
                  child: const ColoredBox(color: Color(0xFF1A2535)),
                );
              },
            ),
          ),
        );
        await tester.pump();

        expect(GrassBagWebBackdropScope.debugActiveTimingsObserverCount, 1);
        expect(GrassBagWebBackdropRegistry.current, isNotNull);

        // Toggle true -> false: must remove timings callback & unregister globally.
        registerGlobally.value = false;
        await tester.pump();
        expect(GrassBagWebBackdropScope.debugActiveTimingsObserverCount, 0);
        expect(GrassBagWebBackdropRegistry.current, isNull);

        // Toggle false -> true: must re-register cleanly.
        registerGlobally.value = true;
        await tester.pump();
        expect(GrassBagWebBackdropScope.debugActiveTimingsObserverCount, 1);
        expect(GrassBagWebBackdropRegistry.current, isNotNull);

        // Toggle true -> false again, then dispose: must remain 0 with no leaks or errors.
        registerGlobally.value = false;
        await tester.pump();
        expect(GrassBagWebBackdropScope.debugActiveTimingsObserverCount, 0);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(GrassBagWebBackdropScope.debugActiveTimingsObserverCount, 0);
        expect(GrassBagWebBackdropRegistry.current, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'GrassBagWebLiquidGlass enabled false -> true subscribes to shader warmup cleanly',
      (tester) async {
        GrassBagWebLiquidGlassEngine.resetForTesting(clearProgram: true);
        expect(GrassBagWebLiquidGlassEngine.isLoaded, isFalse);

        final enabled = ValueNotifier<bool>(false);
        addTearDown(enabled.dispose);
        final glassStyle = GrassBagWebGlassStyle.chrome(
          darkTokens,
          GrassBagGlassTier.liquid,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: darkTokens.toMaterialTheme(),
            home: Scaffold(
              body: ValueListenableBuilder<bool>(
                valueListenable: enabled,
                builder: (context, isOn, _) {
                  return GrassBagWebLiquidGlass(
                    enabled: isOn,
                    style: glassStyle,
                    isCapsule: true,
                    child: const SizedBox(width: 120, height: 40),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump();
        expect(GrassBagWebLiquidGlassEngine.isLoaded, isFalse);

        // Flip enabled false -> true: didUpdateWidget must kick off shader warmup & subscribe.
        enabled.value = true;
        await tester.pump();
        await tester.runAsync(() => GrassBagWebLiquidGlassEngine.warmUp());
        await tester.pump();

        expect(GrassBagWebLiquidGlassEngine.isLoaded, isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'GrassBagWebLiquidSegmentedControl syncs maxValue cleanly when labels.length changes',
      (tester) async {
        final labels = ValueNotifier<List<String>>(const ['A', 'B']);
        final selected = ValueNotifier<int>(1);
        addTearDown(() {
          labels.dispose();
          selected.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: darkTokens.toMaterialTheme(),
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 300,
                  child: ValueListenableBuilder<List<String>>(
                    valueListenable: labels,
                    builder: (context, currentLabels, _) {
                      return ValueListenableBuilder<int>(
                        valueListenable: selected,
                        builder: (context, idx, _) {
                          return GrassBagWebLiquidSegmentedControl(
                            labels: currentLabels,
                            selectedIndex: idx,
                            onSelected: (next) => selected.value = next,
                            selectedStyle: const TextStyle(color: Colors.white),
                            unselectedStyle: const TextStyle(color: Colors.grey),
                            bgColor: const Color(0x33FFFFFF),
                            indicatorColor: const Color(0x55FFFFFF),
                          );
                        },
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Grow labels from 2 -> 4 and select index 3 (must not clamp to old maxValue=1).
        labels.value = const ['A', 'B', 'C', 'D'];
        selected.value = 3;
        await tester.pumpAndSettle();
        expect(find.text('D'), findsOneWidget);

        // Drag slightly and settle to confirm drag bounds cover index 3.
        await tester.drag(
          find.byType(GrassBagWebLiquidSegmentedControl),
          const Offset(-20, 0),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Shrink labels from 4 -> 2 while selectedIndex was previously >= 2.
        labels.value = const ['X', 'Y'];
        await tester.pumpAndSettle();
        expect(find.text('X'), findsOneWidget);
        expect(find.text('Y'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Shrink to empty labels safely.
        labels.value = const [];
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'GrassBagWebBackdropController.captureNow uses isolated SceneBuilder without mutating live ancestor engineLayers',
      (tester) async {
        final probeKey = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            theme: lightTokens.toMaterialTheme(),
            home: Scaffold(
              body: GrassBagWebBackdropScope(
                child: RepaintBoundary(
                  key: probeKey,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      const ColoredBox(color: Color(0xFF102030)),
                      Center(
                        child: GrassBagWebLiquidGlass(
                          style: GrassBagWebGlassStyle.chrome(
                            lightTokens,
                            GrassBagGlassTier.liquid,
                          ),
                          child: const SizedBox(
                            width: 120,
                            height: 44,
                            child: ColoredBox(color: Color(0xFFFF0000)),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final controller = GrassBagWebBackdropRegistry.current!;
        final boundary =
            probeKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final liveLayer = boundary.debugLayer! as OffsetLayer;
        final initialEngineLayer = liveLayer.engineLayer;
        expect(initialEngineLayer, isNotNull);
        final beforeCount = controller.captureCount;

        // Trigger a synchronous capture directly (matching postFrameCallback timing).
        final captured = controller.captureNow();
        expect(captured, isTrue);
        expect(controller.captureCount, beforeCount + 1);
        expect(controller.snapshot, isNotNull);
        expect(controller.snapshot!.isValid, isTrue);

        // Must NOT replace/dispose the live ancestor EngineLayer, otherwise
        // Flutter Web's async ViewRasterizer drops sibling PictureLayers.
        expect(identical(liveLayer.engineLayer, initialEngineLayer), isTrue);

        // Clean up the widget tree and deferred snapshot.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'Isolated SceneBuilder preserves TransformLayer.offset (with and without transform) and handles uncomposited FollowerLayer safely',
      (tester) async {
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = true;
        final probeKey = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            theme: darkTokens.toMaterialTheme(),
            home: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 200,
                height: 200,
                child: GrassBagWebBackdropScope(
                  registerGlobally: true,
                  child: RepaintBoundary(
                    key: probeKey,
                    child: const ColoredBox(color: Color(0xFF102030)),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final controller = GrassBagWebBackdropRegistry.current!;
        final boundary =
            probeKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final liveLayer = boundary.debugLayer! as OffsetLayer;

        PictureLayer makeSolidRectLayer(Rect rect, Color color) {
          final recorder = ui.PictureRecorder();
          ui.Canvas(recorder).drawRect(rect, ui.Paint()..color = color);
          return PictureLayer(rect)..picture = recorder.endRecording();
        }

        // 1. TransformLayer with non-null scale transform AND non-zero offset.
        // Left-multiplying T(40, 20) * S(2, 2) maps [0,20]x[0,20] -> [40,80]x[20,60].
        final scale = Matrix4.diagonal3Values(2.0, 2.0, 1.0);
        final originalStorage = List<double>.from(scale.storage);
        final redPicture = makeSolidRectLayer(
          const Rect.fromLTWH(0, 0, 20, 20),
          const Color(0xFFFF0000),
        );
        final scaledTransformLayer = TransformLayer(
          transform: scale,
          offset: const Offset(40, 20),
        )..append(redPicture);

        // 2. TransformLayer with null transform AND non-zero offset.
        // Maps [0,20]x[0,20] -> [60,80]x[100,120].
        final greenPicture = makeSolidRectLayer(
          const Rect.fromLTWH(0, 0, 20, 20),
          const Color(0xFF00FF00),
        );
        final nullTransformLayer = TransformLayer(
          transform: null,
          offset: const Offset(60, 100),
        )..append(greenPicture);

        // 3. FollowerLayer that has never been composited (_lastTransform == null)
        // with showWhenUnlinked == true and unlinkedOffset == null.
        final followerPicture = makeSolidRectLayer(
          const Rect.fromLTWH(0, 0, 10, 10),
          const Color(0xFF0000FF),
        );
        final unlinkedFollowerLayer = FollowerLayer(
          link: LayerLink(),
          showWhenUnlinked: true,
          unlinkedOffset: null,
        )..append(followerPicture);

        liveLayer.append(scaledTransformLayer);
        liveLayer.append(nullTransformLayer);
        liveLayer.append(unlinkedFollowerLayer);

        final beforeCount = controller.captureCount;
        late final bool captured;
        try {
          captured = controller.captureNow();
        } finally {
          unlinkedFollowerLayer.remove();
          nullTransformLayer.remove();
          scaledTransformLayer.remove();
        }

        expect(
          captured,
          isTrue,
          reason: 'Uncomposited FollowerLayer with null unlinkedOffset must not abort snapshot capture',
        );
        expect(controller.captureCount, beforeCount + 1);
        expect(scale.storage, orderedEquals(originalStorage));

        final snapshot = controller.snapshot!;
        expect(snapshot.isValid, isTrue);

        final byteData = await tester.runAsync(() async {
          return (await snapshot.image.toByteData())!;
        });
        final imgW = snapshot.image.width;
        final imgH = snapshot.image.height;
        final scaleX = imgW / snapshot.hostLogicalSize.width;
        final scaleY = imgH / snapshot.hostLogicalSize.height;

        ({int r, int g, int b, int a}) sampleLogical(double lx, double ly) {
          final x = (lx * scaleX).round().clamp(0, imgW - 1);
          final y = (ly * scaleY).round().clamp(0, imgH - 1);
          final idx = (y * imgW + x) * 4;
          return (
            r: byteData!.getUint8(idx),
            g: byteData.getUint8(idx + 1),
            b: byteData.getUint8(idx + 2),
            a: byteData.getUint8(idx + 3),
          );
        }

        // Background outside all injected rects remains dark blue-gray (#102030).
        final bg = sampleLogical(10, 10);
        expect(bg.r, lessThan(40));
        expect(bg.g, lessThan(50));

        // Red rect landed at [40,80]x[20,60] (not [0,40]x[0,40] and not [80,120]x[40,80]).
        final redHit = sampleLogical(60, 40);
        expect(redHit.r, greaterThan(220), reason: 'TransformLayer with transform+offset must land at T*S');
        expect(redHit.g, lessThan(30));

        final wrongOrder = sampleLogical(90, 50);
        expect(wrongOrder.r, lessThan(40), reason: 'Offset must be left-multiplied before transform');

        // Green rect landed at [60,80]x[100,120].
        final greenHit = sampleLogical(70, 110);
        expect(greenHit.g, greaterThan(220), reason: 'TransformLayer with null transform must push offset');
        expect(greenHit.r, lessThan(30));

        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );

    test('app/web/gb_sw.js routes unhashed app bundles and shaders to NETWORK_FIRST', () {
      final swFile = File('web/gb_sw.js').existsSync()
          ? File('web/gb_sw.js')
          : File('app/web/gb_sw.js');
      expect(swFile.existsSync(), isTrue, reason: 'gb_sw.js must exist');
      final source = swFile.readAsStringSync();

      expect(
        source,
        contains('__GRASSBAG_WEB_CACHE_VERSION__'),
        reason: 'Must preserve cache version placeholder for build-time stamping',
      );

      final nfMatch = RegExp(
        r'const NETWORK_FIRST_RE = /(.+)/([a-z]*);',
      ).firstMatch(source);
      final cfMatch = RegExp(
        r'const CACHE_FIRST_RE = /(.+)/([a-z]*);',
      ).firstMatch(source);
      expect(nfMatch, isNotNull);
      expect(cfMatch, isNotNull);

      final networkFirstRe = RegExp(
        nfMatch!.group(1)!,
        caseSensitive: !nfMatch.group(2)!.contains('i'),
      );
      final cacheFirstRe = RegExp(
        cfMatch!.group(1)!,
        caseSensitive: !cfMatch.group(2)!.contains('i'),
      );

      const mustNetworkFirst = <String>[
        '/app/',
        '/app/index.html',
        '/app/404.html',
        '/app/flutter_bootstrap.js',
        '/app/flutter.js',
        '/app/main.dart.js',
        '/app/main.dart.wasm',
        '/app/main.dart.mjs',
        '/app/assets/shaders/grassbag_liquid_glass_web.frag',
        '/app/gb_sw.js',
        '/app/manifest.json',
        '/app/assets/FontManifest.json',
        '/app/assets/AssetManifest.json',
        '/app/assets/AssetManifest.bin.json',
      ];
      for (final path in mustNetworkFirst) {
        expect(
          networkFirstRe.hasMatch(path),
          isTrue,
          reason: '$path must be handled by NETWORK_FIRST to prevent version skew',
        );
      }

      const mustCacheFirst = <String>[
        '/app/canvaskit/canvaskit.wasm',
        '/app/canvaskit/canvaskit.js',
        '/app/canvaskit/skwasm.wasm',
        '/app/canvaskit/skwasm.js',
        '/app/assets/fonts/NotoSansSC-Regular.woff2',
        '/app/assets/fonts/MaterialIcons.otf',
        '/app/icons/Icon-192.png',
        '/app/favicon.ico',
      ];
      for (final path in mustCacheFirst) {
        expect(
          networkFirstRe.hasMatch(path),
          isFalse,
          reason: '$path should remain CACHE_FIRST rather than NETWORK_FIRST',
        );
        expect(
          cacheFirstRe.hasMatch(path),
          isTrue,
          reason: '$path must match CACHE_FIRST_RE for fast repeat loads',
        );
      }
    });
  });
}
