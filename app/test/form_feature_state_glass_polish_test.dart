import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/feature_state_widgets.dart';
import 'package:grassbag/ui/sdui/schemastery_form.dart';

Widget _wrapTestApp({
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  required Widget child,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  return MaterialApp(
    theme: baseTheme,
    home: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context).copyWith(highContrast: highContrast),
        child: GrassBagGlassTierScope(
          tier: tier,
          child: Scaffold(body: child),
        ),
      ),
    ),
  );
}

List<CustomPaint> _fresnelRimPaints(WidgetTester tester, Finder root) {
  final matches = find.descendant(of: root, matching: find.byType(CustomPaint));
  final result = <CustomPaint>[];
  for (final element in matches.evaluate()) {
    final widget = element.widget as CustomPaint;
    if (widget.foregroundPainter is GrassBagFresnelRimPainter) {
      result.add(widget);
    }
  }
  return result;
}

void main() {
  const dynamicSchema = <String, dynamic>{
    'type': 'object',
    'properties': {
      'routingMode': {
        'type': 'string',
        'title': '调度策略',
        'description': '选择执行路径',
      },
    },
  };

  const dynamicOpts = <String, List<SchemaDynamicOption>>{
    'routingMode': [
      SchemaDynamicOption(
        value: 'balanced',
        label: '均衡模式',
        description: '默认策略',
      ),
      SchemaDynamicOption(
        value: 'fast',
        label: '极速响应',
        description: '低延迟优先',
      ),
    ],
  };

  group('R18-B2 SchemasteryForm dynamic option cards', () {
    testWidgets(
      'uses flat translucent color without 45° diagonal gradient and delicate 0.55 Fresnel rim without top sheen',
      (tester) async {
        for (final brightness in [Brightness.light, Brightness.dark]) {
          for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
            await tester.pumpWidget(
              _wrapTestApp(
                brightness: brightness,
                tier: tier,
                child: SchemasteryForm(
                  schema: dynamicSchema,
                  initialValues: const {'routingMode': 'balanced'},
                  dynamicOptions: dynamicOpts,
                  tier: tier,
                  showJsonToggle: false,
                  onSubmit: (_) async => null,
                ),
              ),
            );
            await tester.pumpAndSettle();

            final selectedCard = find.ancestor(
              of: find.text('均衡模式'),
              matching: find.byType(AnimatedContainer),
            );
            final unselectedCard = find.ancestor(
              of: find.text('极速响应'),
              matching: find.byType(AnimatedContainer),
            );

            for (final cardFinder in [selectedCard, unselectedCard]) {
              expect(cardFinder, findsOneWidget);
              final container = tester.widget<AnimatedContainer>(cardFinder);
              final dec = container.decoration as ShapeDecoration;
              expect(dec.gradient, isNull, reason: 'No 45° diagonal LinearGradient');
              expect(dec.color, isNotNull, reason: 'Uses flat calm single color');
            }

            // Check Fresnel rim painter directly wrapping each card
            final optionWrapFinder = find.ancestor(
              of: find.text('均衡模式'),
              matching: find.byType(GrassBagSpringTap),
            );
            final rimPaints = _fresnelRimPaints(tester, optionWrapFinder);
            expect(rimPaints, hasLength(1));
            final rim = rimPaints.single.foregroundPainter! as GrassBagFresnelRimPainter;
            expect(rim.paintTopSheen, isFalse);
            expect(rim.strokeWidth, 0.55);

            final unselectedWrapFinder = find.ancestor(
              of: find.text('极速响应'),
              matching: find.byType(GrassBagSpringTap),
            );
            final unselectedRims = _fresnelRimPaints(tester, unselectedWrapFinder);
            expect(unselectedRims, hasLength(1));
            final unselectedRim =
                unselectedRims.single.foregroundPainter! as GrassBagFresnelRimPainter;
            expect(unselectedRim.paintTopSheen, isFalse);
            expect(unselectedRim.strokeWidth, 0.55);
          }
        }
      },
    );

    testWidgets('Solid tier renders 0.75px selected / 0.5px unselected hairline without Fresnel rim', (tester) async {
      await tester.pumpWidget(
        _wrapTestApp(
          brightness: Brightness.light,
          tier: GrassBagGlassTier.solid,
          child: SchemasteryForm(
            schema: dynamicSchema,
            initialValues: const {'routingMode': 'balanced'},
            dynamicOptions: dynamicOpts,
            tier: GrassBagGlassTier.solid,
            showJsonToggle: false,
            onSubmit: (_) async => null,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final selectedWrap = find.ancestor(
        of: find.text('均衡模式'),
        matching: find.byType(GrassBagSpringTap),
      );
      final unselectedWrap = find.ancestor(
        of: find.text('极速响应'),
        matching: find.byType(GrassBagSpringTap),
      );

      expect(_fresnelRimPaints(tester, selectedWrap), isEmpty);
      expect(_fresnelRimPaints(tester, unselectedWrap), isEmpty);

      final selectedDec = tester
          .widget<AnimatedContainer>(
            find.descendant(of: selectedWrap, matching: find.byType(AnimatedContainer)),
          )
          .decoration as ShapeDecoration;
      final unselectedDec = tester
          .widget<AnimatedContainer>(
            find.descendant(of: unselectedWrap, matching: find.byType(AnimatedContainer)),
          )
          .decoration as ShapeDecoration;

      expect(selectedDec.gradient, isNull);
      expect(unselectedDec.gradient, isNull);
      expect((selectedDec.shape as RoundedSuperellipseBorder).side.width, 0.75);
      expect((unselectedDec.shape as RoundedSuperellipseBorder).side.width, 0.5);
    });
  });

  group('R18-B2 GrassBagFeatureEmptyCard calm glass polish', () {
    Widget buildEmpty(GrassBagGlassTier tier) => GrassBagFeatureEmptyCard(
          icon: CupertinoIcons.sparkles,
          title: '暂无运行中的后台任务',
          subtitle: '徽章与胶囊均无斜向塑料反光',
          actionLabel: '新建任务',
          actionIcon: CupertinoIcons.plus,
          onAction: () {},
          secondaryActionLabel: '刷新列表',
          secondaryActionIcon: CupertinoIcons.refresh,
          onSecondaryAction: () {},
          primaryAction: false,
          tier: tier,
        );

    testWidgets(
      'hero icon badge removes 3-stop diagonal LinearGradient and disables top sheen across surfaces',
      (tester) async {
        for (final brightness in [Brightness.light, Brightness.dark]) {
          for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
            await tester.pumpWidget(
              _wrapTestApp(
                brightness: brightness,
                tier: tier,
                child: buildEmpty(tier),
              ),
            );
            await tester.pumpAndSettle();

            final surfaces = tester
                .widgetList<GrassBagFresnelGlassSurface>(find.byType(GrassBagFresnelGlassSurface))
                .toList();
            expect(surfaces.length, 3, reason: '1 hero badge + 2 floating action pills');
            for (final surface in surfaces) {
              expect(surface.paintTopSheen, isFalse);
            }

            // Verify hero icon badge has no LinearGradient DecoratedBox descendant inside its surface
            final badgeSurface = find.ancestor(
              of: find.byIcon(CupertinoIcons.sparkles),
              matching: find.byType(GrassBagFresnelGlassSurface),
            );
            final innerDecorations = find.descendant(
              of: badgeSurface,
              matching: find.byType(DecoratedBox),
            );
            for (final el in innerDecorations.evaluate()) {
              final box = el.widget as DecoratedBox;
              final dec = box.decoration;
              if (dec is ShapeDecoration) {
                expect(dec.gradient, isNull, reason: 'Hero badge must sit on flat uniform glass base');
              } else if (dec is BoxDecoration) {
                expect(dec.gradient, isNull, reason: 'Hero badge must sit on flat uniform glass base');
              }
            }

            // Each surface has strictly 1 Fresnel rim painter with paintTopSheen == false
            for (final s in [
              badgeSurface,
              find.ancestor(
                of: find.text('新建任务'),
                matching: find.byType(GrassBagFresnelGlassSurface),
              ),
              find.ancestor(
                of: find.text('刷新列表'),
                matching: find.byType(GrassBagFresnelGlassSurface),
              ),
            ]) {
              final rims = _fresnelRimPaints(tester, s);
              expect(rims, hasLength(1));
              expect(
                (rims.single.foregroundPainter! as GrassBagFresnelRimPainter).paintTopSheen,
                isFalse,
              );
            }
          }
        }
      },
    );

    testWidgets('Solid tier and High Contrast have zero Fresnel rim overlays or sheen leaks', (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        for (final highContrast in [false, true]) {
          await tester.pumpWidget(
            _wrapTestApp(
              brightness: brightness,
              tier: GrassBagGlassTier.solid,
              highContrast: highContrast,
              child: buildEmpty(GrassBagGlassTier.solid),
            ),
          );
          await tester.pumpAndSettle();

          final surfaces = tester
              .widgetList<GrassBagFresnelGlassSurface>(find.byType(GrassBagFresnelGlassSurface))
              .toList();
          expect(surfaces.length, 3);
          for (final surface in surfaces) {
            expect(surface.paintTopSheen, isFalse);
          }

          // Zero GrassBagFresnelRimPainter overlays anywhere in Solid or High Contrast
          expect(_fresnelRimPaints(tester, find.byType(GrassBagFeatureEmptyCard)), isEmpty);
        }
      }
    });
  });
}
