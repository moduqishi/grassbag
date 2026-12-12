import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

Widget _wrapApp(
  Widget child, {
  Brightness brightness = Brightness.light,
  double opticalStrength = 0.50,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  return GrassBagGlassTierScope(
    tier: tier,
    opticalStrength: opticalStrength,
    child: MaterialApp(
      theme: tokens.toMaterialTheme(),
      home: Scaffold(
        body: Center(child: child),
      ),
    ),
  );
}

void main() {
  tearDown(() {
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null;
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  group('Kyant0 Android Liquid Glass optical style calibration', () {
    test('chrome & button stay single-pass crystal clear (blur <= 2.4dp) and scale with opticalStrength', () {
      final light = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
      final dark = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);

      final btnZero = KyantLiquidGlassStyle.button(
        light,
        GrassBagGlassTier.liquid,
        opticalStrength: 0.0,
      );
      final btnMid = KyantLiquidGlassStyle.button(
        light,
        GrassBagGlassTier.liquid,
        opticalStrength: 0.5,
      );
      final btnMax = KyantLiquidGlassStyle.button(
        light,
        GrassBagGlassTier.liquid,
        opticalStrength: 1.0,
      );

      expect(btnMid.blurRadius, lessThanOrEqualTo(2.4));
      expect(btnZero.chromaticAberration, 0.0);
      expect(btnMid.chromaticAberration, greaterThan(0.15));
      expect(btnMax.chromaticAberration, greaterThan(btnMid.chromaticAberration));
      expect(btnMax.refractionAmount, greaterThan(btnMid.refractionAmount));
      expect(btnMid.refractionHeight, greaterThan(btnZero.refractionHeight));
      expect(btnMid.depthEffect, isTrue);
      expect(btnMid.saturation, greaterThanOrEqualTo(1.5));

      final chromeDark = KyantLiquidGlassStyle.chrome(
        dark,
        GrassBagGlassTier.liquid,
        elevated: true,
        opticalStrength: 0.75,
      );
      expect(chromeDark.blurRadius, lessThanOrEqualTo(2.4));
      expect(chromeDark.refractionHeight, greaterThanOrEqualTo(18.0));
      expect(chromeDark.refractionAmount, greaterThanOrEqualTo(35.0));

      final dropletFull = KyantLiquidGlassStyle.liftedLens(
        light,
        pressProgress: 1.0,
        opticalStrength: 1.0,
        reduceDispersion: false,
      );
      final dropletReduced = KyantLiquidGlassStyle.liftedLens(
        light,
        pressProgress: 1.0,
        opticalStrength: 1.0,
        reduceDispersion: true,
      );
      expect(dropletFull.blurRadius, 0.0);
      expect(dropletFull.chromaticAberration, greaterThan(0.45));
      expect(dropletReduced.chromaticAberration, lessThanOrEqualTo(0.38));
    });
  });

  group('Android Kyant0 routing vs Apple/iOS non-regression', () {
    testWidgets(
      'Android Liquid routes chrome, bar layer, buttons, switch, slider, segmented to Kyant0',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
      expect(GrassBagGlassConfig.useKyantLiquidEngine, isTrue);

      var tappedCircle = 0;
      var tappedPill = 0;
      var tappedPrimary = 0;
      var tappedSecondary = 0;
      var switchVal = false;
      var sliderVal = 0.5;
      var segIdx = 0;

      await tester.pumpWidget(
        _wrapApp(
          SingleChildScrollView(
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
                        onTap: () => tappedCircle++,
                      ),
                      const SizedBox(width: 8),
                      GrassBagGlassPillButton(
                        tier: GrassBagGlassTier.liquid,
                        onTap: () => tappedPill++,
                        child: const Text('Title'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                GrassBagGlass(
                  tier: GrassBagGlassTier.liquid,
                  interactiveGlow: true,
                  padding: const EdgeInsets.all(12),
                  child: const Text('Composer'),
                ),
                const SizedBox(height: 12),
                GrassBagPrimaryGlassButton(
                  label: 'Primary CTA',
                  tier: GrassBagGlassTier.liquid,
                  onTap: () => tappedPrimary++,
                ),
                const SizedBox(height: 8),
                GrassBagSecondaryGlassButton(
                  label: 'Secondary CTA',
                  tier: GrassBagGlassTier.liquid,
                  onTap: () => tappedSecondary++,
                ),
                const SizedBox(height: 12),
                GrassBagGlassSwitch(
                  value: switchVal,
                  tier: GrassBagGlassTier.liquid,
                  onChanged: (v) => switchVal = v,
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: 240,
                  child: GrassBagGlassSlider(
                    value: sliderVal,
                    min: 0,
                    max: 1,
                    divisions: 4,
                    tier: GrassBagGlassTier.liquid,
                    onChanged: (v) => sliderVal = v,
                  ),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: 260,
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
        ),
      );
      await tester.pump();

      // Android Liquid bypasses AdaptiveLiquidGlassLayer & GlassContainer completely
      expect(find.byType(AdaptiveLiquidGlassLayer), findsNothing);
      expect(find.byType(GlassContainer), findsNothing);
      expect(find.byType(KyantInteractiveGlassSurface), findsOneWidget);
      expect(find.byType(KyantInteractiveGlassButton), findsNWidgets(4));
      expect(find.byType(KyantLiquidSwitch), findsOneWidget);
      expect(find.byType(KyantLiquidSlider), findsOneWidget);
      expect(find.byType(KyantLiquidSegmentedControl), findsOneWidget);

      await tester.tap(find.byIcon(CupertinoIcons.add));
      await tester.tap(find.text('Title'));
      await tester.tap(find.text('Primary CTA'));
      await tester.tap(find.text('Secondary CTA'));
      await tester.tap(find.byType(KyantLiquidSwitch));
      await tester.tap(find.text('磨砂'));
      await tester.pumpAndSettle();

      expect(tappedCircle, 1);
      expect(tappedPill, 1);
      expect(tappedPrimary, 1);
      expect(tappedSecondary, 1);
      expect(switchVal, isTrue);
      expect(segIdx, 1);
    });

    testWidgets(
      'Nested GrassBagGlass inside Android Kyant0 sheet obeys Rule 2 (no double glass)',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
      await tester.pumpWidget(
        _wrapApp(
          const GrassBagGlass(
            tier: GrassBagGlassTier.liquid,
            useSheetSettings: true,
            padding: EdgeInsets.all(16),
            child: GrassBagGlass(
              tier: GrassBagGlassTier.liquid,
              padding: EdgeInsets.all(8),
              child: Text('Inner card'),
            ),
          ),
        ),
      );
      await tester.pump();

      // Outer sheet renders 1 KyantLiquidGlass, inner card downgrades cleanly via KyantGlassAncestorScope!
      expect(find.byType(KyantLiquidGlass), findsOneWidget);
      expect(find.byType(KyantGlassAncestorScope), findsOneWidget);
      expect(find.text('Inner card'), findsOneWidget);
    });

    testWidgets(
      'KyantLiquidSlider drag & divisions fire onChanged and onChangeEnd cleanly',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
      var current = 0.0;
      double? ended;

      await tester.pumpWidget(
        _wrapApp(
          StatefulBuilder(
            builder: (context, setState) => SizedBox(
              width: 240,
              child: GrassBagGlassSlider(
                value: current,
                min: 0.0,
                max: 1.0,
                divisions: 4,
                tier: GrassBagGlassTier.liquid,
                onChanged: (v) => setState(() => current = v),
                onChangeEnd: (v) => ended = v,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final sliderRect = tester.getRect(find.byType(KyantLiquidSlider));
      await tester.tapAt(Offset(sliderRect.left + sliderRect.width * 0.76, sliderRect.center.dy));
      await tester.pumpAndSettle();

      expect(current, closeTo(0.75, 0.01));
      expect(ended, closeTo(0.75, 0.01));
    });

    testWidgets(
      'Disabled Android KyantLiquidSwitch & KyantLiquidSlider mount zero Opacity SaveLayers and preserve 44pt slider height',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        await tester.pumpWidget(
          _wrapApp(
            const Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 240,
                  child: GrassBagGlassSlider(
                    key: ValueKey('kyant-disabled-slider'),
                    value: 0.4,
                    min: 0.0,
                    max: 1.0,
                    tier: GrassBagGlassTier.liquid,
                    onChanged: null,
                  ),
                ),
                GrassBagGlassSwitch(
                  key: ValueKey('kyant-disabled-switch'),
                  value: true,
                  tier: GrassBagGlassTier.liquid,
                  onChanged: null,
                ),
              ],
            ),
          ),
        );
        await tester.pump();

        expect(
          tester.getSize(find.byKey(const ValueKey('kyant-disabled-slider'))).height,
          closeTo(44.0, 0.01),
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('kyant-disabled-slider')),
            matching: find.byType(Opacity),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('kyant-disabled-switch')),
            matching: find.byType(Opacity),
          ),
          findsNothing,
        );
      },
    );

    testWidgets(
      'Android KyantInteractiveGlassButton suppresses stretch while GrassBagGlassLongPressTrigger is active',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        await tester.pumpWidget(
          _wrapApp(
            GrassBagGlassLongPressTrigger(
              isCircle: true,
              tier: GrassBagGlassTier.liquid,
              menuBuilder: (_) => GrassBagLongPressMenuSpec(
                items: [
                  GrassBagContextMenuItem(
                    icon: CupertinoIcons.sparkles,
                    label: '菜单项',
                    onTap: () {},
                  ),
                ],
              ),
              child: GrassBagGlassCircleButton(
                key: const ValueKey('kyant-lp-circle'),
                icon: CupertinoIcons.ellipsis,
                tier: GrassBagGlassTier.liquid,
                onTap: () {},
              ),
            ),
          ),
        );
        await tester.pump();

        final resting = tester.widget<KyantInteractiveGlassButton>(
          find.descendant(
            of: find.byKey(const ValueKey('kyant-lp-circle')),
            matching: find.byType(KyantInteractiveGlassButton),
          ),
        );
        expect(resting.suppressStretch, isFalse);

        final gesture = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('kyant-lp-circle'))),
        );
        await tester.pump(const Duration(milliseconds: 520));
        expect(find.text('菜单项'), findsOneWidget);

        final active = tester.widget<KyantInteractiveGlassButton>(
          find.descendant(
            of: find.byKey(const ValueKey('kyant-lp-circle')),
            matching: find.byType(KyantInteractiveGlassButton),
          ),
        );
        expect(active.suppressStretch, isTrue);

        await gesture.up();
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'iOS platform keeps existing Apple / liquid_glass_widgets pipeline untouched',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
      expect(GrassBagGlassConfig.useKyantLiquidEngine, isFalse);

      await tester.pumpWidget(
        _wrapApp(
          const GrassBagGlass(
            tier: GrassBagGlassTier.liquid,
            padding: EdgeInsets.all(12),
            child: Text('iOS Chrome'),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(KyantInteractiveGlassSurface), findsNothing);
      expect(find.byType(GlassContainer), findsOneWidget);
    });
  });
}
