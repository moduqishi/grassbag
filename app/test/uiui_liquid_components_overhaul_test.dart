import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';

Widget _wrapHost(
  Widget child, {
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  Brightness brightness = Brightness.light,
  bool disableAnimations = false,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  return MediaQuery(
    data: MediaQueryData(disableAnimations: disableAnimations),
    child: GrassBagGlassTierScope(
      tier: tier,
      opticalStrength: 0.50,
      child: MaterialApp(
        theme: tokens.toMaterialTheme(),
        home: Scaffold(body: Center(child: child)),
      ),
    ),
  );
}

void main() {
  tearDown(() {
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null;
    GrassBagGlassConfig.webOpticalEngineOverrideForTesting = null;
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  group('UiUiLiquidLensController & analytical spring curves', () {
    testWidgets('enforces exact 220ms lensHangTime on quick tap and stops ticker at rest',
        (tester) async {
      final ctrl = UiUiLiquidLensController(
        vsync: tester,
        style: UiUiLiquidLensStyle.small,
        hangTimeSeconds: 0.22,
      );
      addTearDown(ctrl.dispose);

      final baseline = tester.binding.transientCallbackCount;
      expect(ctrl.liftProgress, 0.0);
      expect(ctrl.isActive, isFalse);

      // Simulate quick tap: lift then immediate lower request.
      ctrl.pulseTap();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(ctrl.liftProgress, greaterThan(0.55));
      expect(ctrl.expansionProgress, greaterThan(0.55));

      // At 160ms (< 220ms hangTime), lens is still lifted!
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(ctrl.liftProgress, greaterThan(0.80));

      // Advance past hangTime + settle duration: returns cleanly to 0 and stops Ticker.
      await tester.pumpAndSettle(const Duration(milliseconds: 16));
      expect(ctrl.liftProgress, closeTo(0.0, 1e-3));
      expect(ctrl.expansionProgress, closeTo(0.0, 1e-3));
      expect(ctrl.isActive, isFalse);
      expect(tester.binding.transientCallbackCount, baseline);
    });

    test('UiUiSpringCurve & UiUiSheetCurveSeven satisfy boundary & monotonic/overshoot invariants', () {
      expect(UiUiGlassSprings.morphEjectCurve.transform(0.0), 0.0);
      expect(UiUiGlassSprings.morphEjectCurve.transform(1.0), 1.0);
      expect(UiUiGlassSprings.morphAbsorbCurve.transform(0.0), 0.0);
      expect(UiUiGlassSprings.morphAbsorbCurve.transform(1.0), 1.0);

      // Underdamped eject spring (damping 0.75) rises swiftly past 1.0 before settling.
      var peak = 0.0;
      for (var i = 1; i < 100; i++) {
        final v = UiUiGlassSprings.morphEjectCurve.transform(i / 100.0);
        if (v > peak) peak = v;
      }
      expect(peak, greaterThan(1.005));

      // Sheet Curve 7 (critically damped, mass=3, stiffness=1000) is strictly monotonic in [0, 1].
      expect(UiUiGlassSprings.sheetCurve.transform(0.0), 0.0);
      expect(UiUiGlassSprings.sheetCurve.transform(1.0), 1.0);
      var prev = 0.0;
      for (var i = 1; i <= 100; i++) {
        final cur = UiUiGlassSprings.sheetCurve.transform(i / 100.0);
        expect(cur, greaterThanOrEqualTo(prev));
        expect(cur, lessThanOrEqualTo(1.0001));
        prev = cur;
      }

      // Point-space rubberband is identity inside [min, max] and asymptotic outside.
      expect(UiUiGlassSprings.rubberbandPoints(30.0, 20.5, 42.5), 30.0);
      final over = UiUiGlassSprings.rubberbandPoints(80.0, 20.5, 42.5, limit: 12.0);
      expect(over, greaterThan(42.5));
      expect(over, lessThan(42.5 + 12.0));
      final under = UiUiGlassSprings.rubberbandPoints(-20.0, 20.5, 42.5, limit: 12.0);
      expect(under, lessThan(20.5));
      expect(under, greaterThan(20.5 - 12.0));
    });
  });

  group('GrassBagLiquidSwitch (UiUi SwitchModernVisualElement + LiquidLens)', () {
    testWidgets('zero shaders at rest, lifts into expanded KyantLiquidGlass lens on press & drag with rubberband',
        (tester) async {
      GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
      GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

      var val = false;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (ctx, setState) => _wrapHost(
            GrassBagLiquidSwitch(
              value: val,
              onChanged: (next) => setState(() => val = next),
            ),
          ),
        ),
      );
      await tester.pump();

      // At rest: zero KyantLiquidGlass shader overhead!
      expect(find.byType(KyantLiquidGlass), findsNothing);

      // Press down & hold -> thumb lifts IMMEDIATELY into crystal-clear refracting droplet (> 37x24)!
      final center = tester.getCenter(find.byType(GrassBagLiquidSwitch));
      final gesture = await tester.startGesture(center, kind: PointerDeviceKind.touch);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.byType(KyantLiquidGlass), findsOneWidget);
      final liftedSize = tester.getSize(find.byType(KyantLiquidGlass));
      expect(liftedSize.width, greaterThan(44.0));
      expect(liftedSize.height, greaterThan(29.0));

      // Drag right past end (testing over-drag rubberband + toggle to ON)
      await gesture.moveBy(const Offset(54, 0));
      await tester.pump(const Duration(milliseconds: 32));
      await gesture.up();
      await tester.pumpAndSettle();

      expect(val, isTrue);
      // Settled back at rest -> zero GPU shaders!
      expect(find.byType(KyantLiquidGlass), findsNothing);

      // Quick tap toggles back OFF and blooms the lifted lens during hangTime!
      await tester.tap(find.byType(GrassBagLiquidSwitch));
      await tester.pump(const Duration(milliseconds: 48));
      expect(val, isFalse);
      expect(find.byType(KyantLiquidGlass), findsOneWidget);

      await tester.pumpAndSettle();
      expect(find.byType(KyantLiquidGlass), findsNothing);
    });

    testWidgets('adapts cleanly across liquid/frosted/solid tiers and disableAnimations',
        (tester) async {
      GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
      GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

      for (final tier in GrassBagGlassTier.values) {
        var val = false;
        await tester.pumpWidget(
          StatefulBuilder(
            builder: (ctx, setState) => _wrapHost(
              GrassBagLiquidSwitch(
                value: val,
                tier: tier,
                onChanged: (next) => setState(() => val = next),
              ),
              tier: tier,
            ),
          ),
        );
        await tester.tap(find.byType(GrassBagLiquidSwitch));
        await tester.pump(const Duration(milliseconds: 48));
        expect(val, isTrue);
        if (tier == GrassBagGlassTier.liquid) {
          expect(find.byType(KyantLiquidGlass), findsOneWidget);
        } else {
          expect(find.byType(KyantLiquidGlass), findsNothing);
        }
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      // disableAnimations suppresses lifted lens while toggling instantly!
      var reducedVal = false;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (ctx, setState) => _wrapHost(
            GrassBagLiquidSwitch(
              value: reducedVal,
              onChanged: (next) => setState(() => reducedVal = next),
            ),
            disableAnimations: true,
          ),
        ),
      );
      await tester.tap(find.byType(GrassBagLiquidSwitch));
      await tester.pump(const Duration(milliseconds: 32));
      expect(reducedVal, isTrue);
      expect(find.byType(KyantLiquidGlass), findsNothing);
    });
  });

  group('GrassBagLiquidSegmentedControl (UiUi SegmentedControl + LiquidLens)', () {
    testWidgets('supports tap and direct drag across segments with lifted refracting lens & edge rubberband',
        (tester) async {
      GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
      GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

      var selected = 0;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (ctx, setState) => _wrapHost(
            SizedBox(
              width: 300,
              child: GrassBagLiquidSegmentedControl(
                labels: const ['液态玻璃', '磨砂', '纯色'],
                selectedIndex: selected,
                onSelected: (i) => setState(() => selected = i),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(KyantLiquidGlass), findsNothing);

      // Tap second segment -> switches immediately & lifts crystal lens OVER text labels!
      await tester.tap(find.text('磨砂'));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(selected, 1);
      expect(find.byType(KyantLiquidGlass), findsOneWidget);
      // Lifted lens expands wider & taller than a single segment!
      final lensSize = tester.getSize(find.byType(KyantLiquidGlass));
      expect(lensSize.width, greaterThan(100.0));
      expect(lensSize.height, greaterThan(40.0));

      await tester.pumpAndSettle();
      expect(find.byType(KyantLiquidGlass), findsNothing);

      // Touch-down on active segment ('磨砂') & drag right to '纯色' + beyond edge (rubberband)
      final segCenter = tester.getCenter(find.text('磨砂'));
      final drag = await tester.startGesture(segCenter, kind: PointerDeviceKind.touch);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.byType(KyantLiquidGlass), findsOneWidget);

      await drag.moveBy(const Offset(135, 0));
      await tester.pump(const Duration(milliseconds: 32));
      await drag.up();
      await tester.pumpAndSettle();

      expect(selected, 2);
      expect(find.byType(KyantLiquidGlass), findsNothing);
    });

    testWidgets('adapts across frosted/solid tiers and disableAnimations cleanly',
        (tester) async {
      GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
      GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

      for (final tier in [GrassBagGlassTier.frosted, GrassBagGlassTier.solid]) {
        var idx = 0;
        await tester.pumpWidget(
          StatefulBuilder(
            builder: (ctx, setState) => _wrapHost(
              SizedBox(
                width: 280,
                child: GrassBagLiquidSegmentedControl(
                  labels: const ['液态玻璃', '磨砂', '纯色'],
                  selectedIndex: idx,
                  tier: tier,
                  onSelected: (i) => setState(() => idx = i),
                ),
              ),
              tier: tier,
            ),
          ),
        );
        await tester.tap(find.text('纯色'));
        await tester.pump(const Duration(milliseconds: 48));
        expect(idx, 2);
        expect(find.byType(KyantLiquidGlass), findsNothing);
        await tester.pumpAndSettle();
      }

      var reducedIdx = 0;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (ctx, setState) => _wrapHost(
            SizedBox(
              width: 280,
              child: GrassBagLiquidSegmentedControl(
                labels: const ['液态玻璃', '磨砂', '纯色'],
                selectedIndex: reducedIdx,
                onSelected: (i) => setState(() => reducedIdx = i),
              ),
            ),
            disableAnimations: true,
          ),
        ),
      );
      await tester.tap(find.text('磨砂'));
      await tester.pump(const Duration(milliseconds: 32));
      expect(reducedIdx, 1);
      expect(find.byType(KyantLiquidGlass), findsNothing);
    });
  });

  group('GrassBagLiquidSlider (UiUi SliderGlassVisualElement + LiquidLens)', () {
    testWidgets('lifts into 1.55x crystal lens on drag, handles over-drag rubberband & settles cleanly',
        (tester) async {
      GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
      GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

      var val = 0.5;
      var endedVal = -1.0;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (ctx, setState) => _wrapHost(
            SizedBox(
              width: 260,
              child: GrassBagLiquidSlider(
                value: val,
                min: 0.0,
                max: 1.0,
                onChanged: (v) => setState(() => val = v),
                onChangeEnd: (v) => endedVal = v,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(KyantLiquidGlass), findsNothing);

      final rect = tester.getRect(find.byType(GrassBagLiquidSlider));
      final drag = await tester.startGesture(rect.center, kind: PointerDeviceKind.touch);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.byType(KyantLiquidGlass), findsOneWidget);
      final liftedSize = tester.getSize(find.byType(KyantLiquidGlass));
      expect(liftedSize.width, greaterThan(45.0));
      expect(liftedSize.height, greaterThan(28.0));

      // Drag far right past max to exercise over-drag rubberband & elastic track stretch!
      await drag.moveBy(const Offset(180, 0));
      await tester.pump(const Duration(milliseconds: 32));
      await drag.up();
      await tester.pumpAndSettle();

      expect(val, closeTo(1.0, 0.02));
      expect(endedVal, closeTo(1.0, 0.02));
      expect(find.byType(KyantLiquidGlass), findsNothing);
    });
  });

  group('GrassBagSpringTap FlexLift & GrassBagMaterializeTransition anchor spring', () {
    testWidgets('GrassBagSpringTap(flexLift: true) lifts >1.0 on press, stretches on drag, respects disableAnimations',
        (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        _wrapHost(
          GrassBagSpringTap(
            flexLift: true,
            isCircle: true,
            enablePointerGlow: true,
            onTap: () => taps++,
            child: const SizedBox(
              width: 44,
              height: 44,
              child: Center(child: Text('+')),
            ),
          ),
        ),
      );
      await tester.pump();

      final center = tester.getCenter(find.text('+'));
      final g = await tester.startGesture(center, kind: PointerDeviceKind.touch);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }

      final tf = tester.widget<Transform>(
        find.descendant(
          of: find.byType(GrassBagSpringTap),
          matching: find.byType(Transform),
        ).first,
      );
      expect(tf.transform.storage[0], greaterThan(1.01));

      await g.up();
      await tester.pumpAndSettle();
      expect(taps, 1);

      final restTf = tester.widget<Transform>(
        find.descendant(
          of: find.byType(GrassBagSpringTap),
          matching: find.byType(Transform),
        ).first,
      );
      expect(restTf.transform.storage[0], closeTo(1.0, 1e-4));
    });

    testWidgets('GrassBagMaterializeTransition grows from alignment anchor with UiUi spring & atomic sync',
        (tester) async {
      GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
      GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

      final anim = AnimationController(
        vsync: tester,
        duration: const Duration(milliseconds: 300),
      );
      addTearDown(anim.dispose);

      await tester.pumpWidget(
        _wrapHost(
          GrassBagMaterializeTransition(
            animation: anim,
            tier: GrassBagGlassTier.liquid,
            alignment: Alignment.bottomRight,
            scaleFrom: 0.88,
            child: const GrassBagGlass(
              tier: GrassBagGlassTier.liquid,
              borderRadius: 20,
              child: Padding(
                padding: EdgeInsets.all(12),
                child: Text('锚点弹簧菜单'),
              ),
            ),
          ),
        ),
      );

      anim.value = 0.5;
      await tester.pump();

      final scaleTransition = tester.widget<ScaleTransition>(
        find.descendant(
          of: find.byType(GrassBagMaterializeTransition),
          matching: find.byType(ScaleTransition),
        ),
      );
      expect(scaleTransition.alignment, Alignment.bottomRight);
      // At t=0.5, UiUi morphEjectCurve is well ahead of linear/cubic, giving crisp snappy growth!
      expect(scaleTransition.scale.value, greaterThan(0.95));

      // Verify strict 1:1 atomic sync between KyantLiquidGlass visibility and foreground opacity!
      final glass = tester.widget<KyantLiquidGlass>(find.byType(KyantLiquidGlass));
      final ink = tester.widget<GrassBagControlledOpacity>(
        find.byType(GrassBagControlledOpacity),
      );
      expect(glass.visibility, closeTo(0.5, 1e-6));
      expect(ink.opacity, closeTo(0.5, 1e-6));
    });

    testWidgets(
      'Apple HIG Regular vs Clear calibration: top nav bar & composer blur scrolled text while lifted lenses stay crystal clear',
      (tester) async {
        GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

        for (final brightness in Brightness.values) {
          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
          final navBar = GrassBagGlassConfig.navBarSettings(tokens, GrassBagGlassTier.liquid);
          expect(navBar.frost, greaterThanOrEqualTo(12.0));
          expect(navBar.frostOpacity, greaterThanOrEqualTo(0.60));
          expect(navBar.blur, lessThanOrEqualTo(2.0));

          final regChrome = KyantLiquidGlassStyle.chrome(
            tokens,
            GrassBagGlassTier.liquid,
            textBackdropBlur: true,
          );
          expect(regChrome.regularSamples, 16);
          expect(regChrome.blurRadius, greaterThanOrEqualTo(5.0));
          expect(regChrome.surfaceColor.a, greaterThanOrEqualTo(0.84));

          final mediaClear = KyantLiquidGlassStyle.chrome(
            tokens,
            GrassBagGlassTier.liquid,
            clear: true,
          );
          expect(mediaClear.regularSamples, 0);
          expect(mediaClear.blurRadius, 0.0);

          final lens = KyantLiquidGlassStyle.liftedLens(tokens, pressProgress: 1.0);
          expect(lens.regularSamples, 0);
          expect(lens.blurRadius, 0.0);
        }

        await tester.pumpWidget(
          _wrapHost(
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GrassBagGlassPillButton(
                  tier: GrassBagGlassTier.liquid,
                  onTap: () {},
                  child: const Text('MacBook Pro · 标题栏'),
                ),
                GrassBagGlassCircleButton(
                  icon: Icons.add,
                  tier: GrassBagGlassTier.liquid,
                  onTap: () {},
                ),
                GrassBagGlassPillButton(
                  tier: GrassBagGlassTier.liquid,
                  clearGlass: true,
                  onTap: () {},
                  child: const Text('媒体全屏'),
                ),
              ],
            ),
          ),
        );
        await tester.pump();

        final navPill = tester.widget<KyantLiquidGlass>(
          find.ancestor(
            of: find.text('MacBook Pro · 标题栏'),
            matching: find.byType(KyantLiquidGlass),
          ),
        );
        expect(navPill.style.regularSamples, 16);
        expect(navPill.style.blurRadius, greaterThanOrEqualTo(5.0));
        expect(navPill.style.surfaceColor.a, greaterThanOrEqualTo(0.84));

        final navOrb = tester.widget<KyantLiquidGlass>(
          find.ancestor(
            of: find.byIcon(Icons.add),
            matching: find.byType(KyantLiquidGlass),
          ),
        );
        expect(navOrb.style.regularSamples, 16);
        expect(navOrb.style.blurRadius, greaterThanOrEqualTo(5.0));

        final clearPill = tester.widget<KyantLiquidGlass>(
          find.ancestor(
            of: find.text('媒体全屏'),
            matching: find.byType(KyantLiquidGlass),
          ),
        );
        expect(clearPill.style.regularSamples, 0);
        expect(clearPill.style.blurRadius, 0.0);
      },
    );
  });
}
