import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';

void main() {
  group('UiUiSpring exact analytical physics', () {
    test('duration + bounce produces critically damped, underdamped, and overdamped regimes', () {
      final smooth = UiUiSpring.smooth(duration: 0.4);
      final snappy = UiUiSpring.snappy(duration: 0.4);
      final bouncy = UiUiSpring.bouncy(duration: 0.4);
      final overdamped = UiUiSpring(duration: 0.4, bounce: -0.35);

      expect(smooth.angularFrequency, closeTo(0.0, 1e-9));
      expect(smooth.dampingRatio, closeTo(1.0, 1e-6));
      expect(snappy.angularFrequency, greaterThan(0.0));
      expect(snappy.dampingRatio, closeTo(0.85, 1e-6));
      expect(bouncy.dampingRatio, closeTo(0.70, 1e-6));
      expect(overdamped.angularFrequency, lessThan(0.0));
      expect(overdamped.dampingRatio, greaterThan(1.0));

      // Underdamped bouncy spring overshoots 1.0 before settling; smooth never overshoots.
      var maxSmooth = 0.0;
      var maxBouncy = 0.0;
      for (var ms = 0; ms <= 800; ms += 10) {
        final t = ms / 1000.0;
        final vs = smooth.value(1.0, t);
        final vb = bouncy.value(1.0, t);
        if (vs > maxSmooth) maxSmooth = vs;
        if (vb > maxBouncy) maxBouncy = vb;
      }
      expect(maxSmooth, lessThanOrEqualTo(1.0001));
      expect(maxBouncy, greaterThan(1.02));
      expect(smooth.value(1.0, 2.0), closeTo(1.0, 1e-4));
      expect(overdamped.value(1.0, 3.0), closeTo(1.0, 1e-3));
    });

    test('fromSettlingDuration solves Newton-Raphson root accurately across damping ratios', () {
      for (final ratio in <double>[0.70, 0.85, 1.0]) {
        const targetSettling = 0.35;
        final spring = UiUiSpring.fromSettlingDuration(targetSettling, ratio, epsilon: 0.001);
        expect(spring.dampingRatio, closeTo(ratio, 1e-5));
        expect(spring.stiffness, greaterThan(0.0));
        expect(spring.damping, greaterThan(0.0));

        // Displacement at targetSettling should already be very close to 1.0
        final vAtSettle = spring.value(1.0, targetSettling);
        expect((vAtSettle - 1.0).abs(), lessThan(0.02));
        // And converged cleanly well within 2x settlingDuration
        expect(spring.value(1.0, targetSettling * 2.0), closeTo(1.0, 0.001));

        final desc = spring.toSpringDescription();
        expect(desc.mass, closeTo(1.0, 1e-9));
        expect(desc.stiffness, closeTo(spring.stiffness, 1e-9));
        expect(desc.damping, closeTo(spring.damping, 1e-9));
      }
    });

    test('UiUiSpringChannel preserves velocity on mid-flight retarget and settles cleanly', () {
      final ch = UiUiSpringChannel(
        initialValue: 0.0,
        spring: UiUiSpring.fromResponse(0.30, 0.85),
      );
      ch.retarget(1.0);
      // Advance 50ms -> moving positively with nonzero velocity
      ch.advance(0.05);
      expect(ch.position, greaterThan(0.05));
      expect(ch.velocity, greaterThan(0.5));

      final prevPos = ch.position;
      final prevVel = ch.velocity;
      ch.retarget(0.0);
      expect(ch.position, prevPos);
      expect(ch.velocity, prevVel);

      var settled = false;
      for (var i = 0; i < 120; i++) {
        settled = ch.advance(1.0 / 60.0);
        if (settled) break;
      }
      expect(settled, isTrue);
      expect(ch.position, 0.0);
      expect(ch.velocity, 0.0);
    });

    test('UiUiGlassSprings.rubberband is identity inside [0, 1] and smoothly asymptotic outside', () {
      expect(UiUiGlassSprings.rubberband(0.5, 200.0), 0.5);
      expect(UiUiGlassSprings.rubberband(0.0, 200.0), 0.0);
      expect(UiUiGlassSprings.rubberband(1.0, 200.0), 1.0);

      final over1 = UiUiGlassSprings.rubberband(1.2, 200.0);
      final over2 = UiUiGlassSprings.rubberband(2.0, 200.0);
      expect(over1, greaterThan(1.0));
      expect(over2, greaterThan(over1));
      expect(over2, lessThan(1.0 + 12.0 / 200.0));

      final under = UiUiGlassSprings.rubberband(-0.5, 200.0);
      expect(under, lessThan(0.0));
      expect(under, greaterThan(-12.0 / 200.0));
    });
  });

  group('UiUiFlexSolver & UiUiFlexAnimator elastic glass deformation', () {
    test('size-adaptive lift stays gentle on large pills and responsive on compact circles', () {
      final orbTarget = UiUiFlexSolver.computeTarget(
        size: const Size(44, 44),
        active: true,
      );
      final wideBarTarget = UiUiFlexSolver.computeTarget(
        size: const Size(320, 56),
        active: true,
      );
      expect(orbTarget.scaleX, greaterThan(1.03));
      expect(orbTarget.scaleX, lessThanOrEqualTo(1.09));
      expect(wideBarTarget.scaleX, greaterThan(1.01));
      expect(wideBarTarget.scaleX, lessThan(orbTarget.scaleX));
    });

    test('horizontal drag creates volume-preserving anisotropic stretch (scaleX > scaleY)', () {
      final dragged = UiUiFlexSolver.computeTarget(
        size: const Size(140, 44),
        active: true,
        translation: const Offset(48, 0),
        internalTranslation: const Offset(16, 0),
      );
      expect(dragged.scaleX, greaterThan(dragged.scaleY));
      expect(dragged.translationX, greaterThan(0.0));
      expect(dragged.translationY, closeTo(0.0, 1e-6));
    });

    test('UiUiFlexAnimator engages, tracks, releases, and respects reduceMotion=true', () {
      final anim = UiUiFlexAnimator();
      expect(anim.isAtRest, isTrue);

      anim.engage(size: const Size(48, 48), localTouch: const Offset(20, 20));
      for (var i = 0; i < 8; i++) {
        anim.advance(1.0 / 60.0);
      }
      expect(anim.scaleX, greaterThan(1.02));
      expect(anim.glowOpacity, greaterThan(0.5));

      anim.track(
        size: const Size(48, 48),
        localTouch: const Offset(36, 24),
        translation: const Offset(32, 4),
      );
      for (var i = 0; i < 6; i++) {
        anim.advance(1.0 / 60.0);
      }
      expect(anim.glowPosition.dx, greaterThan(22.0));

      anim.release(size: const Size(48, 48));
      var settled = false;
      for (var i = 0; i < 180; i++) {
        settled = anim.advance(1.0 / 60.0);
        if (settled) break;
      }
      expect(settled, isTrue);
      expect(anim.isAtRest, isTrue);
      expect(anim.scaleX, 1.0);
      expect(anim.glowOpacity, 0.0);

      // reduceMotion == true keeps animator locked at exact rest with zero glow or scale jump.
      anim.engage(
        size: const Size(48, 48),
        localTouch: const Offset(18, 18),
        reduceMotion: true,
      );
      expect(anim.isAtRest, isTrue);
      expect(anim.scaleX, 1.0);
      expect(anim.glowOpacity, 0.0);
    });
  });

  group('KyantInteractiveGlassButton Flex motion & disableAnimations accessibility', () {
    testWidgets('press lifts with Flex transform & touch glow, and disableAnimations suppresses motion',
        (tester) async {
      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
      final style = KyantLiquidGlassStyle.button(tokens, GrassBagGlassTier.liquid, clear: true);

      Widget buildScene({required bool disableAnimations, required VoidCallback onTap}) {
        return MediaQuery(
          data: MediaQueryData(disableAnimations: disableAnimations),
          child: MaterialApp(
            theme: tokens.toMaterialTheme(),
            home: Scaffold(
              body: Center(
                child: KyantInteractiveGlassButton(
                  style: style,
                  width: 120,
                  height: 46,
                  onTap: onTap,
                  child: const Text('Flex'),
                ),
              ),
            ),
          ),
        );
      }

      // 1. Standard animations enabled: pointer down produces active lift scale & glow!
      var taps = 0;
      await tester.pumpWidget(buildScene(disableAnimations: false, onTap: () => taps++));
      await tester.pump();

      final center = tester.getCenter(find.text('Flex'));
      final gesture = await tester.startGesture(center, kind: PointerDeviceKind.touch);
      for (var frame = 0; frame < 5; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
      }

      final glassDuringPress = tester.widget<KyantLiquidGlass>(find.byType(KyantLiquidGlass));
      expect(glassDuringPress.pressIntensity, greaterThan(0.65));

      final transformFinder = find.ancestor(
        of: find.byType(KyantLiquidGlass),
        matching: find.byType(Transform),
      );
      final pressedMatrix = tester.widget<Transform>(transformFinder.first).transform;
      expect(pressedMatrix.storage[0], greaterThan(1.01)); // scaleX > 1.0

      await gesture.up();
      await tester.pumpAndSettle();
      expect(taps, 1);

      final glassAtRest = tester.widget<KyantLiquidGlass>(find.byType(KyantLiquidGlass));
      expect(glassAtRest.pressIntensity, closeTo(0.0, 0.01));

      // 2. MediaQuery.disableAnimations == true: zero scale lift & zero glow, tap still fires!
      await tester.pumpWidget(buildScene(disableAnimations: true, onTap: () => taps++));
      await tester.pump();

      final reducedGesture = await tester.startGesture(center, kind: PointerDeviceKind.touch);
      await tester.pump(const Duration(milliseconds: 64));

      final reducedGlass = tester.widget<KyantLiquidGlass>(find.byType(KyantLiquidGlass));
      expect(reducedGlass.pressIntensity, 0.0);
      final reducedMatrix = tester.widget<Transform>(transformFinder.first).transform;
      expect(reducedMatrix.storage[0], closeTo(1.0, 1e-6));

      await reducedGesture.up();
      await tester.pump();
      expect(taps, 2);
    });
  });
}
