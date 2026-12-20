import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/flutter_impeller_backend.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityScope;

Widget _wrapControl({
  required Widget child,
  required Brightness brightness,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool disableAnimations = false,
  bool reduceMotionScope = false,
}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  return MaterialApp(
    theme: ThemeData(
      brightness: brightness,
      extensions: [tokens],
    ),
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(420, 320),
        platformBrightness: brightness,
        highContrast: highContrast,
        disableAnimations: disableAnimations,
      ),
      child: GlassAccessibilityScope(
        reduceTransparency: reduceTransparency,
        reduceMotion: reduceMotionScope,
        child: GrassBagGlassTierScope(
          tier: tier,
          child: Scaffold(
            body: Center(
              child: SizedBox(
                width: 340,
                child: child,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('GbAppleHigSegmentedControl R37-B1', () {
    testWidgets(
      'dark liquid/frosted remove cold blue-gray 0xFF343E4E and use neutral translucent glass',
      (tester) async {
        for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
          await tester.pumpWidget(
            _wrapControl(
              brightness: Brightness.dark,
              tier: tier,
              child: GbAppleHigSegmentedControl(
                labels: const ['全部', '进行中', '已完成'],
                selectedIndex: 1,
                onSelected: (_) {},
              ),
            ),
          );
          await tester.pumpAndSettle();

          final outer = tester.widget<Container>(
            find
                .descendant(
                  of: find.byType(GbAppleHigSegmentedControl),
                  matching: find.byType(Container),
                )
                .first,
          );
          final outerDeco = outer.decoration! as ShapeDecoration;
          final outerColor = outerDeco.color!;
          expect(outerColor.r, closeTo(1.0, 0.001));
          expect(outerColor.g, closeTo(1.0, 0.001));
          expect(outerColor.b, closeTo(1.0, 0.001));
          expect(outerColor.a, greaterThan(0.0));
          expect(outerColor.a, lessThan(0.20));

          final thumbBox = tester.widget<DecoratedBox>(
            find.descendant(
              of: find.byType(GbAppleHigSegmentedControl),
              matching: find.byType(DecoratedBox),
            ).last,
          );
          final thumbDeco = thumbBox.decoration as ShapeDecoration;
          final thumbColor = thumbDeco.color!;
          expect(thumbColor, isNot(equals(const Color(0xFF343E4E))));
          expect(thumbColor.r, closeTo(1.0, 0.001));
          expect(thumbColor.g, closeTo(1.0, 0.001));
          expect(thumbColor.b, closeTo(1.0, 0.001));
          expect(
            thumbColor.a,
            closeTo(tier == GrassBagGlassTier.frosted ? 0.24 : 0.19, 0.005),
          );
          expect(thumbDeco.shadows, isNull);
        }
      },
    );

    testWidgets(
      'highContrast and reduceTransparency fall back to solid fills with 1px StadiumBorder',
      (tester) async {
        for (final brightness in Brightness.values) {
          for (final mode in ['highContrast', 'reduceTransparency', 'solid']) {
            final isHC = mode == 'highContrast';
            final isRT = mode == 'reduceTransparency';
            final tier = mode == 'solid'
                ? GrassBagGlassTier.solid
                : GrassBagGlassTier.liquid;

            await tester.pumpWidget(
              _wrapControl(
                brightness: brightness,
                tier: tier,
                highContrast: isHC,
                reduceTransparency: isRT,
                child: GbAppleHigSegmentedControl(
                  labels: const ['全部', '进行中', '已完成'],
                  selectedIndex: 1,
                  onSelected: (_) {},
                ),
              ),
            );
            await tester.pumpAndSettle();

            final outer = tester.widget<Container>(
              find
                  .descendant(
                    of: find.byType(GbAppleHigSegmentedControl),
                    matching: find.byType(Container),
                  )
                  .first,
            );
            final outerDeco = outer.decoration! as ShapeDecoration;
            expect(outerDeco.color!.a, closeTo(1.0, 0.001));
            final outerShape = outerDeco.shape as StadiumBorder;
            expect(outerShape.side.width, equals(1.0));
            expect(outerShape.side.style, equals(BorderStyle.solid));

            final thumbBox = tester.widget<DecoratedBox>(
              find.descendant(
                of: find.byType(GbAppleHigSegmentedControl),
                matching: find.byType(DecoratedBox),
              ).last,
            );
            final thumbDeco = thumbBox.decoration as ShapeDecoration;
            expect(thumbDeco.color, isNot(equals(const Color(0xFF343E4E))));
            expect(thumbDeco.color!.a, closeTo(1.0, 0.001));
            expect(thumbDeco.shadows, isNull);
            final thumbShape = thumbDeco.shape as StadiumBorder;
            expect(thumbShape.side.width, equals(1.0));
            expect(thumbShape.side.style, equals(BorderStyle.solid));
          }
        }
      },
    );

    testWidgets(
      'scrollable mode applies 1px StadiumBorder in highContrast and zero animation duration under disableAnimations',
      (tester) async {
        await tester.pumpWidget(
          _wrapControl(
            brightness: Brightness.dark,
            highContrast: true,
            disableAnimations: true,
            child: GbAppleHigSegmentedControl(
              labels: const ['选项一', '选项二', '选项三', '选项四', '选项五', '选项六'],
              selectedIndex: 2,
              onSelected: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        final outer = tester.widget<Container>(
          find
              .descendant(
                of: find.byType(GbAppleHigSegmentedControl),
                matching: find.byType(Container),
              )
              .first,
        );
        final outerDeco = outer.decoration! as ShapeDecoration;
        expect(outerDeco.color!.a, closeTo(1.0, 0.001));
        final outerShape = outerDeco.shape as StadiumBorder;
        expect(outerShape.side.width, equals(1.0));

        final animatedContainers = tester.widgetList<AnimatedContainer>(
          find.descendant(
            of: find.byType(GbAppleHigSegmentedControl),
            matching: find.byType(AnimatedContainer),
          ),
        );
        expect(animatedContainers, isNotEmpty);
        for (final ac in animatedContainers) {
          expect(ac.duration, equals(Duration.zero));
        }
      },
    );

    testWidgets(
      'non-scroll transitions degrade to Duration.zero when disableAnimations is true',
      (tester) async {
        await tester.pumpWidget(
          _wrapControl(
            brightness: Brightness.dark,
            disableAnimations: true,
            child: GbAppleHigSegmentedControl(
              labels: const ['全部', '进行中', '已完成'],
              selectedIndex: 0,
              onSelected: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        final animatedAlign = tester.widget<AnimatedAlign>(
          find.descendant(
            of: find.byType(GbAppleHigSegmentedControl),
            matching: find.byType(AnimatedAlign),
          ),
        );
        expect(animatedAlign.duration, equals(Duration.zero));

        final animatedOpacities = tester.widgetList<AnimatedOpacity>(
          find.descendant(
            of: find.byType(GbAppleHigSegmentedControl),
            matching: find.byType(AnimatedOpacity),
          ),
        );
        expect(animatedOpacities, isNotEmpty);
        for (final ao in animatedOpacities) {
          expect(ao.duration, equals(Duration.zero));
        }
      },
    );
  });

  group('GbAppleHigSwitch R37-B1', () {
    testWidgets(
      'removes shadows in dark and highContrast, keeps single subtle shadow in light non-HC',
      (tester) async {
        for (final cfg in [
          (brightness: Brightness.dark, hc: false, expectShadow: false),
          (brightness: Brightness.dark, hc: true, expectShadow: false),
          (brightness: Brightness.light, hc: true, expectShadow: false),
          (brightness: Brightness.light, hc: false, expectShadow: true),
        ]) {
          await tester.pumpWidget(
            _wrapControl(
              brightness: cfg.brightness,
              highContrast: cfg.hc,
              child: GbAppleHigSwitch(
                value: false,
                onChanged: (_) {},
                activeColor: const Color(0xFF34C759),
                inactiveColor: const Color(0x363C3C43),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final containers = tester
              .widgetList<AnimatedContainer>(
                find.descendant(
                  of: find.byType(GbAppleHigSwitch),
                  matching: find.byType(AnimatedContainer),
                ),
              )
              .toList();
          expect(containers.length, equals(2));

          final trackDeco = containers.first.decoration! as ShapeDecoration;
          final thumbDeco = containers.last.decoration! as ShapeDecoration;
          final trackShape = trackDeco.shape as StadiumBorder;
          final thumbShape = thumbDeco.shape as StadiumBorder;

          if (cfg.hc) {
            expect(trackDeco.color!.a, closeTo(1.0, 0.001));
            expect(trackShape.side.width, equals(1.0));
            expect(thumbShape.side.width, equals(1.0));
          }
          if (cfg.expectShadow) {
            expect(thumbDeco.shadows, isNotNull);
            expect(thumbDeco.shadows!.length, equals(1));
            expect(thumbDeco.shadows!.first.color.a, lessThanOrEqualTo(0.08));
          } else {
            expect(thumbDeco.shadows, isNull);
          }
        }
      },
    );

    testWidgets(
      'degrades all switch animations to Duration.zero under disableAnimations',
      (tester) async {
        await tester.pumpWidget(
          _wrapControl(
            brightness: Brightness.dark,
            disableAnimations: true,
            child: GbAppleHigSwitch(
              value: true,
              onChanged: (_) {},
              activeColor: const Color(0xFF30D158),
              inactiveColor: const Color(0x4DEBEBF5),
            ),
          ),
        );
        await tester.pumpAndSettle();

        for (final ac in tester.widgetList<AnimatedContainer>(
          find.descendant(
            of: find.byType(GbAppleHigSwitch),
            matching: find.byType(AnimatedContainer),
          ),
        )) {
          expect(ac.duration, equals(Duration.zero));
        }
        final align = tester.widget<AnimatedAlign>(
          find.descendant(
            of: find.byType(GbAppleHigSwitch),
            matching: find.byType(AnimatedAlign),
          ),
        );
        expect(align.duration, equals(Duration.zero));
      },
    );
  });

  group('GbAppleHigSlider R37-B1', () {
    testWidgets(
      'removes shadows in dark and highContrast, reinforces track/thumb borders in HC, keeps subtle single shadow in light',
      (tester) async {
        for (final cfg in [
          (brightness: Brightness.dark, hc: false, rt: false, expectShadow: false),
          (brightness: Brightness.dark, hc: true, rt: false, expectShadow: false),
          (brightness: Brightness.light, hc: true, rt: false, expectShadow: false),
          (brightness: Brightness.light, hc: false, rt: true, expectShadow: true),
          (brightness: Brightness.light, hc: false, rt: false, expectShadow: true),
        ]) {
          await tester.pumpWidget(
            _wrapControl(
              brightness: cfg.brightness,
              highContrast: cfg.hc,
              reduceTransparency: cfg.rt,
              child: GbAppleHigSlider(
                value: 0.5,
                min: 0.0,
                max: 1.0,
                divisions: 4,
                activeColor: const Color(0xFF0A84FF),
                inactiveColor: const Color(0x38FFFFFF),
                onChanged: (_) {},
              ),
            ),
          );
          await tester.pumpAndSettle();

          final trackContainers = tester
              .widgetList<Container>(
                find.descendant(
                  of: find.byType(GbAppleHigSlider),
                  matching: find.byType(Container),
                ),
              )
              .where((c) =>
                  c.decoration is ShapeDecoration &&
                  (c.decoration! as ShapeDecoration).shape is StadiumBorder)
              .toList();
          expect(trackContainers.length, equals(2));
          final inactiveDeco =
              trackContainers.first.decoration! as ShapeDecoration;
          final activeDeco =
              trackContainers.last.decoration! as ShapeDecoration;
          final inactiveShape = inactiveDeco.shape as StadiumBorder;
          final activeShape = activeDeco.shape as StadiumBorder;

          if (cfg.hc || cfg.rt) {
            expect(inactiveDeco.color!.a, closeTo(1.0, 0.001));
          }
          if (cfg.hc) {
            expect(inactiveShape.side.width, equals(1.0));
            expect(activeShape.side.width, equals(0.75));
          }

          final tickDecorations = tester
              .widgetList<Container>(
                find.descendant(
                  of: find.byType(GbAppleHigSlider),
                  matching: find.byType(Container),
                ),
              )
              .map((c) => c.decoration)
              .whereType<BoxDecoration>()
              .where((d) => d.shape == BoxShape.circle)
              .toList();
          expect(tickDecorations.length, equals(3));
          for (final tick in tickDecorations) {
            if (cfg.brightness == Brightness.dark) {
              expect(tick.color!.a, closeTo(cfg.hc ? 0.56 : 0.24, 0.01));
            } else {
              expect(tick.color!.a, closeTo(cfg.hc ? 0.44 : 0.16, 0.01));
            }
          }

          final thumbContainer = tester.widget<AnimatedContainer>(
            find.descendant(
              of: find.byType(GbAppleHigSlider),
              matching: find.byType(AnimatedContainer),
            ),
          );
          final thumbDeco = thumbContainer.decoration! as ShapeDecoration;
          final thumbShape = thumbDeco.shape as CircleBorder;
          expect(thumbShape.side.width, equals(cfg.hc ? 1.0 : (cfg.rt ? 0.6 : 0.5)));

          if (cfg.expectShadow) {
            expect(thumbDeco.shadows, isNotNull);
            expect(thumbDeco.shadows!.length, equals(1));
            expect(thumbDeco.shadows!.first.color.a, lessThanOrEqualTo(0.08));
          } else {
            expect(thumbDeco.shadows, isNull);
          }
        }
      },
    );

    testWidgets(
      'degrades slider thumb animation to Duration.zero under disableAnimations',
      (tester) async {
        await tester.pumpWidget(
          _wrapControl(
            brightness: Brightness.dark,
            disableAnimations: true,
            child: GbAppleHigSlider(
              value: 0.4,
              min: 0.0,
              max: 1.0,
              activeColor: const Color(0xFF56B0EE),
              inactiveColor: const Color(0x38FFFFFF),
              onChanged: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        final thumbContainer = tester.widget<AnimatedContainer>(
          find.descendant(
            of: find.byType(GbAppleHigSlider),
            matching: find.byType(AnimatedContainer),
          ),
        );
        expect(thumbContainer.duration, equals(Duration.zero));
      },
    );
  });
}
