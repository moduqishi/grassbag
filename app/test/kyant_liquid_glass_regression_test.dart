import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

Future<ui.Image> _drawBackdrop(int width, int height, void Function(ui.Canvas) paint) async {
  final recorder = ui.PictureRecorder();
  paint(ui.Canvas(recorder));
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(width, height);
  } finally {
    picture.dispose();
  }
}

Future<ByteData> _renderShaderBytes(
  ui.FragmentProgram program,
  ui.Image backdrop,
  Float64List uniforms,
  int width,
  int height,
) async {
  final shader = program.fragmentShader();
  try {
    for (var i = 0; i < 48; i++) {
      shader.setFloat(i, uniforms[i]);
    }
    shader.setImageSampler(0, backdrop);
    final img = await _drawBackdrop(width, height, (canvas) {
      canvas.drawRect(
        ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
        ui.Paint()..shader = shader,
      );
    });
    try {
      return (await img.toByteData())!;
    } finally {
      img.dispose();
    }
  } finally {
    shader.dispose();
  }
}

int _rgbaAt(ByteData bytes, int width, int x, int y) =>
    bytes.getUint32((y * width + x) * 4);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null;
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  group('KyantLiquidGlass high-DPR geometry & RenderView transform regression (v2.4.2 fix)', () {
    for (final dpr in <double>[1.0, 2.75, 3.0, 3.5]) {
      testWidgets(
        'drawer uBoxBounds, uCornerRadii, and uLensParams stay 1x DPR (never dpr^2) at DPR=$dpr',
        (tester) async {
          const logicalViewport = Size(390, 844);
          final physicalViewport = Size(
            (logicalViewport.width * dpr).roundToDouble(),
            (logicalViewport.height * dpr).roundToDouble(),
          );
          tester.view.physicalSize = physicalViewport;
          tester.view.devicePixelRatio = dpr;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
          final sheetStyle = KyantLiquidGlassStyle.sheet(tokens, GrassBagGlassTier.liquid);
          final drawerKey = GlobalKey();

          await tester.pumpWidget(
            MaterialApp(
              theme: tokens.toMaterialTheme(),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(10, 56, 10, 24),
                    child: SizedBox(
                      key: drawerKey,
                      width: 280,
                      height: 700,
                      child: KyantLiquidGlass(
                        style: sheetStyle,
                        borderRadius: BorderRadius.circular(28),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          final renderBox = drawerKey.currentContext!.findRenderObject()! as RenderBox;
          final resolved = KyantLiquidGlass.debugResolveLogicalTransform(renderBox);
          final canonical = renderBox.getTransformTo(null);

          // Must match Flutter's canonical getTransformTo(null) (stops before RenderView).
          expect(MatrixUtils.matrixEquals(resolved, canonical), isTrue);

          // Logical rect must NOT be scaled by DPR (the v2.4.2 bug applied RenderView._rootTransform).
          final logicalRect = MatrixUtils.transformRect(resolved, Offset.zero & renderBox.size);
          expect(logicalRect.left, closeTo(10.0, 0.01));
          expect(logicalRect.top, closeTo(56.0, 0.01));
          expect(logicalRect.width, closeTo(280.0, 0.01));
          expect(logicalRect.height, closeTo(700.0, 0.01));

          final uniforms = KyantLiquidGlass.debugComputeShaderUniforms(
            renderBox: renderBox,
            style: sheetStyle,
            borderRadius: BorderRadius.circular(28),
            isDark: false,
            devicePixelRatio: dpr,
            rootPhysicalSize: physicalViewport,
            pressPos: const Offset(40, 80),
            pressIntensity: 0.5,
          );

          // uPassSize == rootPhysicalSize
          expect(uniforms[0], closeTo(physicalViewport.width, 0.01));
          expect(uniforms[1], closeTo(physicalViewport.height, 0.01));

          // uBoxBounds == logical * dpr (NEVER logical * dpr^2!)
          expect(uniforms[2], closeTo(10.0 * dpr, 0.05));
          expect(uniforms[3], closeTo(56.0 * dpr, 0.05));
          expect(uniforms[4], closeTo(280.0 * dpr, 0.05));
          expect(uniforms[5], closeTo(700.0 * dpr, 0.05));

          // uCornerRadii == 28 * dpr (NEVER 28 * dpr^2!)
          expect(uniforms[6], closeTo(28.0 * dpr, 0.05));
          expect(uniforms[7], closeTo(28.0 * dpr, 0.05));
          expect(uniforms[8], closeTo(28.0 * dpr, 0.05));
          expect(uniforms[9], closeTo(28.0 * dpr, 0.05));

          // uLensParams == refraction * dpr (scaleFactor == 1.0, NEVER dpr!)
          expect(uniforms[10], closeTo(sheetStyle.refractionHeight * dpr, 0.05));
          expect(uniforms[11], closeTo(sheetStyle.refractionAmount * dpr, 0.05));

          // uInteractiveParams touch coordinates == pressPos * dpr (NEVER dpr^2!)
          expect(uniforms[34], closeTo(40.0 * dpr, 0.05));
          expect(uniforms[35], closeTo(80.0 * dpr, 0.05));
        },
      );
    }

    testWidgets(
      'compiled kyant_liquid_glass.frag shades exact drawer top & offset button pixels at DPR=3.0',
      (tester) async {
        const dpr = 3.0;
        const physW = 360;
        const physH = 480;
        const physicalViewport = Size(360, 480); // logical 120 x 160
        tester.view.physicalSize = physicalViewport;
        tester.view.devicePixelRatio = dpr;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final program = await tester.runAsync(
          () => ui.FragmentProgram.fromAsset(KyantLiquidGlassEngine.shaderAssetPath),
        );
        expect(program, isNotNull);

        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
        final drawerStyle = KyantLiquidGlassStyle.sheet(tokens, GrassBagGlassTier.liquid);
        final buttonStyle = KyantLiquidGlassStyle.button(tokens, GrassBagGlassTier.liquid);
        final drawerKey = GlobalKey();
        final buttonKey = GlobalKey();

        await tester.pumpWidget(
          MaterialApp(
            theme: tokens.toMaterialTheme(),
            home: Scaffold(
              body: Stack(
                children: [
                  Positioned(
                    left: 8,
                    top: 16,
                    width: 68,
                    height: 120,
                    child: SizedBox(
                      key: drawerKey,
                      child: KyantLiquidGlass(
                        style: drawerStyle,
                        borderRadius: BorderRadius.circular(10),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 84,
                    top: 100,
                    width: 28,
                    height: 28,
                    child: SizedBox(
                      key: buttonKey,
                      child: KyantLiquidGlass(
                        style: buttonStyle,
                        isCircle: true,
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();

        final drawerBox = drawerKey.currentContext!.findRenderObject()! as RenderBox;
        final buttonBox = buttonKey.currentContext!.findRenderObject()! as RenderBox;

        final drawerUniforms = KyantLiquidGlass.debugComputeShaderUniforms(
          renderBox: drawerBox,
          style: drawerStyle,
          borderRadius: BorderRadius.circular(10),
          isDark: false,
          devicePixelRatio: dpr,
          rootPhysicalSize: physicalViewport,
        );
        final buttonUniforms = KyantLiquidGlass.debugComputeShaderUniforms(
          renderBox: buttonBox,
          style: buttonStyle,
          borderRadius: BorderRadius.circular(14),
          isCircle: true,
          isDark: false,
          devicePixelRatio: dpr,
          rootPhysicalSize: physicalViewport,
        );

        // Dark saturated backdrop so any active Light-mode glass surface visibly lifts luminance
        // compared to raw 1-tap passthrough outside the glass shape.
        final backdrop = await tester.runAsync(
          () => _drawBackdrop(physW, physH, (c) {
            c.drawColor(const ui.Color(0xFF183048), ui.BlendMode.src);
          }),
        );
        addTearDown(() => backdrop?.dispose());
        final rawBytes = await tester.runAsync(() => backdrop!.toByteData());
        final drawerBytes = await tester.runAsync(
          () => _renderShaderBytes(program!, backdrop!, drawerUniforms, physW, physH),
        );
        final buttonBytes = await tester.runAsync(
          () => _renderShaderBytes(program!, backdrop!, buttonUniforms, physW, physH),
        );

        // Drawer physical bounds: left=24, top=48, width=204, height=360 -> [24..228, 48..408].
        // Upper header strip inside drawer (e.g. physical (120, 72), corresponding to the area
        // above the horizontal cut line in the v2.4.2 bug!) MUST be actively shaded by glass!
        expect(
          _rgbaAt(drawerBytes!, physW, 120, 72),
          isNot(_rgbaAt(rawBytes!, physW, 120, 72)),
          reason: 'Drawer upper header region must be inside uBoxBounds and shaded, not passthrough',
        );
        // Outside drawer (e.g. physical (8, 20)) MUST stay exact byte-identical passthrough.
        expect(
          _rgbaAt(drawerBytes, physW, 8, 20),
          _rgbaAt(rawBytes, physW, 8, 20),
        );

        // Offset circular button physical bounds: left=252, top=300, size=84x84 -> center=(294, 342).
        // Under the v2.4.2 dpr^2 bug, its uBoxBounds shifted to (756, 900) completely off-screen,
        // causing 100% passthrough. Now its center MUST be actively shaded!
        expect(
          _rgbaAt(buttonBytes!, physW, 294, 342),
          isNot(_rgbaAt(rawBytes, physW, 294, 342)),
          reason: 'Offset floating glass button must be shaded at its true physical position',
        );
        // Outside button (e.g. physical (40, 40)) stays passthrough.
        expect(
          _rgbaAt(buttonBytes, physW, 40, 40),
          _rgbaAt(rawBytes, physW, 40, 40),
        );
      },
    );

    for (final dpr in <double>[1.0, 2.75, 3.0, 3.5]) {
      testWidgets(
        'compiled shader preserves exact bounds, refraction, Key+Fill rim & press glow at DPR=$dpr',
        (tester) async {
          const logicalViewport = Size(160, 120);
          final physW = (logicalViewport.width * dpr).round();
          final physH = (logicalViewport.height * dpr).round();
          final physicalViewport = Size(physW.toDouble(), physH.toDouble());
          tester.view.physicalSize = physicalViewport;
          tester.view.devicePixelRatio = dpr;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final program = await tester.runAsync(
            () => ui.FragmentProgram.fromAsset(KyantLiquidGlassEngine.shaderAssetPath),
          );
          expect(program, isNotNull);

          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
          final pillStyle = KyantLiquidGlassStyle.button(
            tokens,
            GrassBagGlassTier.liquid,
            clear: true,
          );
          final pillKey = GlobalKey();

          await tester.pumpWidget(
            MaterialApp(
              theme: tokens.toMaterialTheme(),
              home: Scaffold(
                body: Stack(
                  children: [
                    Positioned(
                      left: 20,
                      top: 30,
                      width: 112,
                      height: 44,
                      child: SizedBox(
                        key: pillKey,
                        child: KyantLiquidGlass(
                          style: pillStyle,
                          isCapsule: true,
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
          await tester.pump();

          final pillBox = pillKey.currentContext!.findRenderObject()! as RenderBox;
          final restUniforms = KyantLiquidGlass.debugComputeShaderUniforms(
            renderBox: pillBox,
            style: pillStyle,
            borderRadius: BorderRadius.zero,
            isCapsule: true,
            isDark: true,
            devicePixelRatio: dpr,
            rootPhysicalSize: physicalViewport,
          );
          final pressedUniforms = KyantLiquidGlass.debugComputeShaderUniforms(
            renderBox: pillBox,
            style: pillStyle,
            borderRadius: BorderRadius.zero,
            isCapsule: true,
            isDark: true,
            devicePixelRatio: dpr,
            rootPhysicalSize: physicalViewport,
            pressPos: const Offset(48, 22),
            pressIntensity: 1.0,
          );

          // Two-tone backdrop: deep navy upper half, vivid teal lower half with a sharp horizontal
          // seam crossing the pill at logical y=42 to verify real geometric refraction & rim optics.
          final seamY = (42.0 * dpr).roundToDouble();
          final backdrop = await tester.runAsync(
            () => _drawBackdrop(physW, physH, (c) {
              c.drawRect(
                ui.Rect.fromLTWH(0, 0, physW.toDouble(), seamY),
                ui.Paint()..color = const ui.Color(0xFF142236),
              );
              c.drawRect(
                ui.Rect.fromLTWH(0, seamY, physW.toDouble(), physH - seamY),
                ui.Paint()..color = const ui.Color(0xFF1E88A8),
              );
            }),
          );
          addTearDown(() => backdrop?.dispose());
          final rawBytes = await tester.runAsync(() => backdrop!.toByteData());
          final restBytes = await tester.runAsync(
            () => _renderShaderBytes(program!, backdrop!, restUniforms, physW, physH),
          );
          final pressedBytes = await tester.runAsync(
            () => _renderShaderBytes(program!, backdrop!, pressedUniforms, physW, physH),
          );

          int lumaAt(ByteData bytes, int x, int y) {
            final idx = (y * physW + x) * 4;
            final r = bytes.getUint8(idx);
            final g = bytes.getUint8(idx + 1);
            final b = bytes.getUint8(idx + 2);
            return (0.2126 * r + 0.7152 * g + 0.0722 * b).round();
          }

          // 1. Outside pill (logical (6, 6) and (145, 95)) must stay exact passthrough (zero drift).
          final outX1 = (6.0 * dpr).round();
          final outY1 = (6.0 * dpr).round();
          final outX2 = (145.0 * dpr).round();
          final outY2 = (95.0 * dpr).round();
          expect(_rgbaAt(restBytes!, physW, outX1, outY1), _rgbaAt(rawBytes!, physW, outX1, outY1));
          expect(_rgbaAt(restBytes, physW, outX2, outY2), _rgbaAt(rawBytes, physW, outX2, outY2));

          // 2. Top-left Key Light rim inside the curved corner (approx 45° along capsule left cap:
          //    center=(20+22=42, 30+22=52), radius=22 -> inner rim at (42 - 14.8, 52 - 14.8) = (27.2, 37.2))
          //    MUST be visibly brighter than the raw dark navy backdrop!
          final keyX = (27.2 * dpr).round().clamp(0, physW - 1);
          final keyY = (37.2 * dpr).round().clamp(0, physH - 1);
          expect(
            lumaAt(restBytes, keyX, keyY),
            greaterThan(lumaAt(rawBytes, keyX, keyY) + 18),
            reason: 'Top-left Key specular rim must illuminate inside the capsule at DPR=$dpr',
          );

          // 3. Center of pressed pill at touch location (logical (20+48=68, 30+22=52)) must glow
          //    brighter than at rest while remaining strictly inside bounds.
          final touchX = (68.0 * dpr).round();
          final touchY = (52.0 * dpr).round();
          expect(
            lumaAt(pressedBytes!, touchX, touchY),
            greaterThan(lumaAt(restBytes, touchX, touchY) + 12),
            reason: 'Pressed Flex glow must illuminate around touch point at DPR=$dpr',
          );
          expect(_rgbaAt(pressedBytes, physW, outX1, outY1), _rgbaAt(rawBytes, physW, outX1, outY1));
        },
      );
    }

    testWidgets(
      'coexisting glass widgets, SlideTransition drawer, Transform.translate/scale keep independent geometry matrices',
      (tester) async {
        const dpr = 3.0;
        const physicalViewport = Size(1170, 2532); // logical 390 x 844
        tester.view.physicalSize = physicalViewport;
        tester.view.devicePixelRatio = dpr;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final tokens = GrassBagTokens.resolve(GrassBagAccent.moss, Brightness.dark);
        final drawerSlide = ValueNotifier<double>(-1.0);
        addTearDown(drawerSlide.dispose);

        final drawerKey = GlobalKey();
        final pillKey = GlobalKey();
        final orbKey = GlobalKey();
        final fresnelKey = GlobalKey();

        await tester.pumpWidget(
          GrassBagGlassTierScope(
            tier: GrassBagGlassTier.liquid,
            child: MaterialApp(
              theme: tokens.toMaterialTheme(),
              home: Scaffold(
                body: Stack(
                  children: [
                    Positioned.fill(
                      child: ValueListenableBuilder<double>(
                        valueListenable: drawerSlide,
                        builder: (_, dxFrac, child) => FractionalTranslation(
                          translation: Offset(dxFrac, 0),
                          child: child,
                        ),
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: Padding(
                            padding: const EdgeInsets.only(left: 12, top: 48),
                            child: SizedBox(
                              key: drawerKey,
                              width: 300,
                              height: 720,
                              child: KyantLiquidGlass(
                                style: KyantLiquidGlassStyle.sheet(tokens, GrassBagGlassTier.liquid),
                                borderRadius: BorderRadius.circular(28),
                                child: const SizedBox.expand(),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 160,
                      top: 64,
                      child: Transform.translate(
                        offset: const Offset(18, 24),
                        child: SizedBox(
                          key: pillKey,
                          width: 140,
                          height: 44,
                          child: KyantLiquidGlass(
                            style: KyantLiquidGlassStyle.chrome(tokens, GrassBagGlassTier.liquid),
                            isCapsule: true,
                            child: const SizedBox.expand(),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 320,
                      top: 740,
                      child: Transform.scale(
                        scale: 0.90,
                        alignment: Alignment.topLeft,
                        child: SizedBox(
                          key: orbKey,
                          width: 48,
                          height: 48,
                          child: KyantLiquidGlass(
                            style: KyantLiquidGlassStyle.button(tokens, GrassBagGlassTier.liquid),
                            isCircle: true,
                            child: const SizedBox.expand(),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 24,
                      top: 620,
                      child: SizedBox(
                        key: fresnelKey,
                        width: 220,
                        height: 84,
                        child: const GrassBagFresnelGlassSurface(
                          borderRadius: 20,
                          child: SizedBox.expand(),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final drawerBox = drawerKey.currentContext!.findRenderObject()! as RenderBox;
        final pillBox = pillKey.currentContext!.findRenderObject()! as RenderBox;
        final orbBox = orbKey.currentContext!.findRenderObject()! as RenderBox;
        final fresnelBox = fresnelKey.currentContext!.findRenderObject()! as RenderBox;

        // Verify matrix instance independence (never sharing a mutable scratch Matrix4).
        final mDrawer = KyantLiquidGlass.debugResolveLogicalTransform(drawerBox);
        final mPill = KyantLiquidGlass.debugResolveLogicalTransform(pillBox);
        final mOrb = KyantLiquidGlass.debugResolveLogicalTransform(orbBox);
        final mFresnel = KyantLiquidGlass.debugResolveLogicalTransform(fresnelBox);

        expect(identical(mDrawer, mPill), isFalse);
        expect(identical(mPill, mOrb), isFalse);
        expect(identical(mOrb, mFresnel), isFalse);

        // Mutating one returned matrix must never affect subsequent reads of others.
        mDrawer.setZero();
        final mPillAgain = KyantLiquidGlass.debugResolveLogicalTransform(pillBox);
        expect(MatrixUtils.matrixEquals(mPill, mPillAgain), isTrue);

        // Verify sliding drawer updates physical uBoxBounds cleanly across animation frames
        // while stationary siblings remain rock-solid and uncorrupted.
        final sheetStyle = KyantLiquidGlassStyle.sheet(tokens, GrassBagGlassTier.liquid);
        final pillStyle = KyantLiquidGlassStyle.chrome(tokens, GrassBagGlassTier.liquid);
        final orbStyle = KyantLiquidGlassStyle.button(tokens, GrassBagGlassTier.liquid);

        for (final frac in <double>[-1.0, -0.5, -0.15, 0.0]) {
          drawerSlide.value = frac;
          await tester.pump();

          final drawerU = KyantLiquidGlass.debugComputeShaderUniforms(
            renderBox: drawerBox,
            style: sheetStyle,
            borderRadius: BorderRadius.circular(28),
            isDark: true,
            devicePixelRatio: dpr,
            rootPhysicalSize: physicalViewport,
          );
          final expectedLogicalX = 12.0 + frac * 390.0;
          expect(drawerU[2], closeTo(expectedLogicalX * dpr, 0.1));
          expect(drawerU[3], closeTo(48.0 * dpr, 0.1));
          expect(drawerU[4], closeTo(300.0 * dpr, 0.1));
          expect(drawerU[5], closeTo(720.0 * dpr, 0.1));

          // Stationary translated pill: logical (160+18=178, 64+24=88), size 140x44, capsule radius 22*dpr=66
          final pillU = KyantLiquidGlass.debugComputeShaderUniforms(
            renderBox: pillBox,
            style: pillStyle,
            borderRadius: BorderRadius.zero,
            isCapsule: true,
            isDark: true,
            devicePixelRatio: dpr,
            rootPhysicalSize: physicalViewport,
          );
          expect(pillU[2], closeTo(178.0 * dpr, 0.1));
          expect(pillU[3], closeTo(88.0 * dpr, 0.1));
          expect(pillU[4], closeTo(140.0 * dpr, 0.1));
          expect(pillU[5], closeTo(44.0 * dpr, 0.1));
          expect(pillU[6], closeTo(22.0 * dpr, 0.1));

          // Scaled circle orb: logical (320, 740), scaled size 43.2x43.2, radius 21.6*dpr
          final orbU = KyantLiquidGlass.debugComputeShaderUniforms(
            renderBox: orbBox,
            style: orbStyle,
            borderRadius: BorderRadius.zero,
            isCircle: true,
            isDark: true,
            devicePixelRatio: dpr,
            rootPhysicalSize: physicalViewport,
          );
          expect(orbU[2], closeTo(320.0 * dpr, 0.1));
          expect(orbU[3], closeTo(740.0 * dpr, 0.1));
          expect(orbU[4], closeTo(48.0 * 0.90 * dpr, 0.1));
          expect(orbU[5], closeTo(48.0 * 0.90 * dpr, 0.1));
          expect(orbU[6], closeTo(24.0 * 0.90 * dpr, 0.1));
          expect(orbU[10], closeTo(orbStyle.refractionHeight * 0.90 * dpr, 0.1));

          // Asymmetric corners on fresnel box remain isolated from capsule/circle siblings.
          const asymRadii = BorderRadius.only(
            topLeft: Radius.circular(24),
            topRight: Radius.circular(12),
            bottomRight: Radius.circular(16),
            bottomLeft: Radius.circular(8),
          );
          final fresnelU = KyantLiquidGlass.debugComputeShaderUniforms(
            renderBox: fresnelBox,
            style: pillStyle,
            borderRadius: asymRadii,
            isDark: true,
            devicePixelRatio: dpr,
            rootPhysicalSize: physicalViewport,
          );
          expect(fresnelU[6], closeTo(24.0 * dpr, 0.1));
          expect(fresnelU[7], closeTo(12.0 * dpr, 0.1));
          expect(fresnelU[8], closeTo(16.0 * dpr, 0.1));
          expect(fresnelU[9], closeTo(8.0 * dpr, 0.1));
        }
      },
    );

    testWidgets(
      'offscreen subpass ancestors (Opacity, ColorFiltered, antiAliasWithSaveLayer) stay aligned at DPR=3.0',
      (tester) async {
        const dpr = 3.0;
        const physicalViewport = Size(1080, 2400); // logical 360 x 800
        tester.view.physicalSize = physicalViewport;
        tester.view.devicePixelRatio = dpr;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
        final opacityChildKey = GlobalKey();
        final colorFilterChildKey = GlobalKey();
        final saveLayerChildKey = GlobalKey();

        await tester.pumpWidget(
          MaterialApp(
            theme: tokens.toMaterialTheme(),
            home: Scaffold(
              body: Stack(
                children: [
                  Positioned(
                    left: 40,
                    top: 100,
                    width: 200,
                    height: 120,
                    child: Opacity(
                      opacity: 0.72,
                      child: Padding(
                        padding: const EdgeInsets.only(left: 15, top: 20),
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: SizedBox(
                            key: opacityChildKey,
                            width: 100,
                            height: 50,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 30,
                    top: 300,
                    width: 180,
                    height: 90,
                    child: ColorFiltered(
                      colorFilter: const ColorFilter.mode(Colors.transparent, BlendMode.dst),
                      child: Padding(
                        padding: const EdgeInsets.only(left: 10, top: 12),
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: SizedBox(
                            key: colorFilterChildKey,
                            width: 80,
                            height: 40,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 20,
                    top: 460,
                    width: 160,
                    height: 80,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(16),
                      clipBehavior: Clip.antiAliasWithSaveLayer,
                      child: Padding(
                        padding: const EdgeInsets.only(left: 8, top: 6),
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: SizedBox(
                            key: saveLayerChildKey,
                            width: 64,
                            height: 32,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();

        final style = KyantLiquidGlassStyle.button(tokens, GrassBagGlassTier.liquid);

        // 1. Fractional Opacity subpass: pass at (40,100)-(240,220) logical => (120,300)-(720,660) phys.
        // Child at (55,120) logical => pass-relative origin (15*3, 20*3) = (45, 60) phys!
        final opBox = opacityChildKey.currentContext!.findRenderObject()! as RenderBox;
        final opPass = KyantLiquidGlass.debugResolvePassPhysical(
          opBox,
          devicePixelRatio: dpr,
          rootPhysicalSize: physicalViewport,
        );
        expect(opPass, const Rect.fromLTRB(120, 300, 720, 660));
        final opU = KyantLiquidGlass.debugComputeShaderUniforms(
          renderBox: opBox,
          style: style,
          borderRadius: BorderRadius.circular(12),
          devicePixelRatio: dpr,
          rootPhysicalSize: physicalViewport,
        );
        expect(opU[2], closeTo(15.0 * dpr, 0.05));
        expect(opU[3], closeTo(20.0 * dpr, 0.05));
        expect(opU[46], closeTo(120.0, 0.05));
        expect(opU[47], closeTo(300.0, 0.05));

        // 2. ColorFiltered subpass (exercises _subpassTypeCache kind == 2):
        final cfBox = colorFilterChildKey.currentContext!.findRenderObject()! as RenderBox;
        final cfPass = KyantLiquidGlass.debugResolvePassPhysical(
          cfBox,
          devicePixelRatio: dpr,
          rootPhysicalSize: physicalViewport,
        );
        expect(cfPass, const Rect.fromLTRB(90, 900, 630, 1170));
        // Second call exercises cache hit path identically.
        expect(
          KyantLiquidGlass.debugResolvePassPhysical(
            cfBox,
            devicePixelRatio: dpr,
            rootPhysicalSize: physicalViewport,
          ),
          cfPass,
        );
        final cfU = KyantLiquidGlass.debugComputeShaderUniforms(
          renderBox: cfBox,
          style: style,
          borderRadius: BorderRadius.circular(10),
          devicePixelRatio: dpr,
          rootPhysicalSize: physicalViewport,
        );
        expect(cfU[2], closeTo(10.0 * dpr, 0.05));
        expect(cfU[3], closeTo(12.0 * dpr, 0.05));

        // 3. ClipRRect(antiAliasWithSaveLayer) subpass:
        final slBox = saveLayerChildKey.currentContext!.findRenderObject()! as RenderBox;
        final slU = KyantLiquidGlass.debugComputeShaderUniforms(
          renderBox: slBox,
          style: style,
          borderRadius: BorderRadius.circular(8),
          devicePixelRatio: dpr,
          rootPhysicalSize: physicalViewport,
        );
        expect(slU[2], closeTo(8.0 * dpr, 0.05));
        expect(slU[3], closeTo(6.0 * dpr, 0.05));
      },
    );
  });

  group('KyantLiquidGlass optical quality & three-tier preservation', () {
    test('core optical parameters (refraction, dispersion, specular rim, sheen) are never degraded', () {
      for (final brightness in Brightness.values) {
        final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

        final liquidBtn = KyantLiquidGlassStyle.button(
          t,
          GrassBagGlassTier.liquid,
          opticalStrength: 0.50,
        );
        final frostedBtn = KyantLiquidGlassStyle.button(
          t,
          GrassBagGlassTier.frosted,
          opticalStrength: 0.50,
        );
        expect(liquidBtn.refractionHeight, greaterThanOrEqualTo(14.0));
        expect(liquidBtn.refractionAmount, greaterThanOrEqualTo(27.0));
        expect(liquidBtn.chromaticAberration, greaterThanOrEqualTo(0.20));
        expect(liquidBtn.depthEffect, isTrue);
        expect(liquidBtn.highlightAlpha, greaterThanOrEqualTo(0.65));
        expect(liquidBtn.specularSheen, greaterThanOrEqualTo(0.55));
        expect(liquidBtn.saturation, greaterThanOrEqualTo(1.55));

        expect(frostedBtn.refractionHeight, 0.0);
        expect(frostedBtn.refractionAmount, 0.0);
        expect(frostedBtn.chromaticAberration, 0.0);
        expect(frostedBtn.blurRadius, greaterThanOrEqualTo(8.0));

        final liquidSheet = KyantLiquidGlassStyle.sheet(
          t,
          GrassBagGlassTier.liquid,
          opticalStrength: 0.50,
        );
        final frostedSheet = KyantLiquidGlassStyle.sheet(
          t,
          GrassBagGlassTier.frosted,
          opticalStrength: 0.50,
        );
        expect(liquidSheet.refractionHeight, greaterThan(10.0));
        expect(liquidSheet.refractionAmount, greaterThan(18.0));
        expect(liquidSheet.blurRadius, greaterThan(3.2));
        expect(frostedSheet.refractionHeight, 0.0);
        expect(frostedSheet.blurRadius, greaterThanOrEqualTo(12.0));

        final prism = KyantLiquidGlassStyle.prismShowcase(
          t,
          GrassBagGlassTier.liquid,
        );
        expect(prism.chromaticAberration, 1.0);
        expect(prism.refractionHeight, 20.0);
        expect(prism.refractionAmount, 36.0);
        expect(prism.specularSheen, greaterThanOrEqualTo(0.85));
      }
    });

    testWidgets(
      'three glass tiers (liquid, frosted, solid) switch cleanly without exceptions',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
        final tierNotifier = ValueNotifier<GrassBagGlassTier>(GrassBagGlassTier.liquid);
        addTearDown(tierNotifier.dispose);

        await tester.pumpWidget(
          ValueListenableBuilder<GrassBagGlassTier>(
            valueListenable: tierNotifier,
            builder: (_, tier, __) => GrassBagGlassTierScope(
              tier: tier,
              child: MaterialApp(
                theme: tokens.toMaterialTheme(),
                home: Scaffold(
                  body: Center(
                    child: GrassBagGlass(
                      tier: tier,
                      useSheetSettings: true,
                      borderRadius: 28,
                      child: const SizedBox(width: 240, height: 120),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(KyantLiquidGlass), findsOneWidget);
        expect(
          tester.widget<KyantLiquidGlass>(find.byType(KyantLiquidGlass)).style.refractionHeight,
          greaterThan(10.0),
        );

        tierNotifier.value = GrassBagGlassTier.frosted;
        await tester.pump();
        // Frosted tier leaves the Kyant refraction path and renders AdaptiveGlass frosted layer.
        expect(find.byType(KyantLiquidGlass), findsNothing);
        expect(find.byType(AdaptiveGlass), findsOneWidget);

        tierNotifier.value = GrassBagGlassTier.solid;
        await tester.pump();
        expect(find.byType(KyantLiquidGlass), findsNothing);
        expect(find.byType(AdaptiveGlass), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
