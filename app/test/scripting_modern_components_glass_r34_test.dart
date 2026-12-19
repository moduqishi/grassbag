import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_modern_components.dart';

Widget _wrapHost({
  required Widget child,
  Brightness brightness = Brightness.light,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool mqHighContrast = false,
  GrassBagAccent accent = GrassBagAccent.teal,
}) {
  final tokens = GrassBagTokens.resolve(accent, brightness);
  final themeData = tokens.toMaterialTheme();
  final miniTheme = MiniAppThemeResolver.resolve(
    hostBrightness: brightness,
    hostTokens: tokens,
    hostGlassTier: tier,
    highContrast: highContrast,
    reduceTransparency: reduceTransparency,
    solidTier: tier == GrassBagGlassTier.solid,
  );

  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: themeData,
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(420, 840),
        devicePixelRatio: 2.0,
        highContrast: mqHighContrast,
      ),
      child: GrassBagGlassTierScope(
        tier: tier,
        child: MiniAppThemeScope(
          theme: miniTheme,
          child: Scaffold(
            body: Center(child: child),
          ),
        ),
      ),
    ),
  );
}

List<BoxShadow>? _shadowsOf(ShapeDecoration? dec) => dec?.shadows;

ShapeDecoration? _shapeDecorationOf(WidgetTester tester, Finder finder) {
  final box = tester.widget<DecoratedBox>(finder);
  return box.decoration is ShapeDecoration
      ? box.decoration as ShapeDecoration
      : null;
}

void main() {
  const brightnesses = [Brightness.light, Brightness.dark];
  const tiers = [
    GrassBagGlassTier.liquid,
    GrassBagGlassTier.frosted,
    GrassBagGlassTier.solid,
  ];

  group('R34-B1 ScriptingAudioPlayerBar artwork tile', () {
    for (final brightness in brightnesses) {
      for (final tier in tiers) {
        testWidgets(
            'renders neutral Fresnel innerWell with zero LinearGradient and zero shadow ($brightness, $tier)',
            (tester) async {
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              tier: tier,
              child: ScriptingAudioPlayerBar(
                title: '夜航船',
                subtitle: 'Spatial Audio',
                isPlaying: true,
                currentSeconds: 60,
                durationSeconds: 240,
                tier: tier,
                onTogglePlay: () {},
              ),
            ),
          );
          await tester.pump();

          final tileFinder =
              find.byKey(const ValueKey('scripting-audio-artwork-tile'));
          expect(tileFinder, findsOneWidget);

          final tile = tester.widget<GrassBagFresnelGlassSurface>(tileFinder);
          expect(tile.innerWell, isTrue);
          expect(tile.paintTopSheen, isFalse);

          // Ensure no 45° LinearGradient and no BoxShadow remain inside the artwork tile.
          final decoratedBoxes = tester.widgetList<DecoratedBox>(
            find.descendant(
              of: tileFinder,
              matching: find.byType(DecoratedBox),
            ),
          );
          var hasRadialGlow = false;
          for (final box in decoratedBoxes) {
            final dec = box.decoration;
            if (dec is BoxDecoration) {
              expect(dec.gradient is LinearGradient, isFalse);
              if (dec.gradient is RadialGradient) hasRadialGlow = true;
              expect(dec.boxShadow, anyOf(isNull, isEmpty));
            } else if (dec is ShapeDecoration) {
              expect(dec.gradient is LinearGradient, isFalse);
              expect(dec.shadows, anyOf(isNull, isEmpty));
            }
          }

          if (tier == GrassBagGlassTier.solid) {
            expect(hasRadialGlow, isFalse);
          } else {
            expect(hasRadialGlow, isTrue);
          }
        });
      }
    }

    testWidgets('omits radial glow and shadows under highContrast',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
          mqHighContrast: true,
          child: const ScriptingAudioPlayerBar(
            title: '高对比测试',
            tier: GrassBagGlassTier.liquid,
          ),
        ),
      );
      await tester.pump();

      final tileFinder =
          find.byKey(const ValueKey('scripting-audio-artwork-tile'));
      final decoratedBoxes = tester.widgetList<DecoratedBox>(
        find.descendant(
          of: tileFinder,
          matching: find.byType(DecoratedBox),
        ),
      );
      for (final box in decoratedBoxes) {
        final dec = box.decoration;
        if (dec is BoxDecoration) {
          expect(dec.gradient, isNull);
          expect(dec.boxShadow, anyOf(isNull, isEmpty));
        } else if (dec is ShapeDecoration) {
          expect(dec.shadows, anyOf(isNull, isEmpty));
        }
      }
    });
  });

  group('R34-B1 ScriptingMediaCard artwork & compact shadow', () {
    for (final brightness in brightnesses) {
      for (final tier in tiers) {
        testWidgets(
            'compact artwork clears shadows in dark/solid and removes LinearGradient ($brightness, $tier)',
            (tester) async {
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              tier: tier,
              child: const ScriptingMediaCard(
                title: '清晨海风',
                subtitle: '中性玻璃封面',
                compact: true,
                playable: true,
              ),
            ),
          );
          await tester.pump();

          final shellFinder =
              find.byKey(const ValueKey('scripting-media-card-artwork-shell'));
          expect(shellFinder, findsOneWidget);
          final shellDec = _shapeDecorationOf(tester, shellFinder);
          final shadows = _shadowsOf(shellDec);

          final expectNoShadow =
              brightness == Brightness.dark || tier == GrassBagGlassTier.solid;
          if (expectNoShadow) {
            expect(shadows, anyOf(isNull, isEmpty));
          } else {
            expect(shadows, hasLength(1));
            expect(shadows!.single.color.a, lessThanOrEqualTo(0.06));
          }

          final bgFinder =
              find.byKey(const ValueKey('scripting-media-card-artwork-bg'));
          expect(bgFinder, findsOneWidget);
          final bgDec =
              tester.widget<DecoratedBox>(bgFinder).decoration as BoxDecoration;
          expect(bgDec.gradient, isNull);

          // No diagonal LinearGradient anywhere inside artwork background.
          final innerBoxes = tester.widgetList<DecoratedBox>(
            find.descendant(
              of: bgFinder,
              matching: find.byType(DecoratedBox),
            ),
          );
          for (final box in innerBoxes) {
            final d = box.decoration;
            if (d is BoxDecoration) {
              expect(d.gradient is LinearGradient, isFalse);
            }
          }
        });
      }
    }

    testWidgets(
        'hero cover artwork omits LinearGradient and radial glow under highContrast',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
          mqHighContrast: true,
          child: const ScriptingMediaCard(
            title: '山谷日落',
            compact: false,
            badge: '4K HDR',
          ),
        ),
      );
      await tester.pump();

      final bgFinder =
          find.byKey(const ValueKey('scripting-media-card-artwork-bg'));
      expect(bgFinder, findsOneWidget);
      final innerBoxes = tester.widgetList<DecoratedBox>(
        find.descendant(
          of: bgFinder,
          matching: find.byType(DecoratedBox),
        ),
      );
      for (final box in innerBoxes) {
        final d = box.decoration;
        if (d is BoxDecoration) {
          expect(d.gradient, isNull);
        }
      }
    });
  });

  group('R34-B1 ScriptingReorderableList drag proxy', () {
    for (final brightness in brightnesses) {
      for (final tier in tiers) {
        testWidgets(
            'proxyDecorator follows optical shadow/border rules ($brightness, $tier)',
            (tester) async {
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              tier: tier,
              child: ScriptingReorderableList(
                items: const [
                  ScriptingReorderableItem(itemKey: '1', child: Text('第一项')),
                  ScriptingReorderableItem(itemKey: '2', child: Text('第二项')),
                ],
                onReorder: (_, __) {},
              ),
            ),
          );
          await tester.pump();

          final listView = tester.widget<ReorderableListView>(
            find.byKey(const ValueKey('scripting-reorderable-list')),
          );
          expect(listView.proxyDecorator, isNotNull);

          // Render proxyDecorator directly at animation=1.0 to inspect lifted surface.
          final proxyWidget = listView.proxyDecorator!(
            const Text('拖拽中'),
            0,
            const AlwaysStoppedAnimation<double>(1.0),
          );
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              tier: tier,
              child: proxyWidget,
            ),
          );
          await tester.pump();

          final proxyFinder =
              find.byKey(const ValueKey('scripting-reorder-proxy-0'));
          expect(proxyFinder, findsOneWidget);
          final dec = _shapeDecorationOf(tester, proxyFinder);
          final shadows = _shadowsOf(dec);
          final expectNoShadow =
              brightness == Brightness.dark || tier == GrassBagGlassTier.solid;
          if (expectNoShadow) {
            expect(shadows, anyOf(isNull, isEmpty));
          } else {
            expect(shadows, hasLength(1));
            expect(shadows!.single.color.a, lessThanOrEqualTo(0.07));
          }

          final shape = dec!.shape as RoundedSuperellipseBorder;
          expect(shape.side.width, closeTo(0.5, 0.01));
        });
      }
    }

    testWidgets('proxyDecorator clears shadow and strengthens edge under highContrast',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
          mqHighContrast: true,
          child: ScriptingReorderableList(
            items: const [
              ScriptingReorderableItem(itemKey: '1', child: Text('第一项')),
              ScriptingReorderableItem(itemKey: '2', child: Text('第二项')),
            ],
            onReorder: (_, __) {},
          ),
        ),
      );
      await tester.pump();

      final listView = tester.widget<ReorderableListView>(
        find.byKey(const ValueKey('scripting-reorderable-list')),
      );
      final proxyWidget = listView.proxyDecorator!(
        const Text('拖拽中'),
        0,
        const AlwaysStoppedAnimation<double>(1.0),
      );
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
          mqHighContrast: true,
          child: proxyWidget,
        ),
      );
      await tester.pump();

      final dec = _shapeDecorationOf(
        tester,
        find.byKey(const ValueKey('scripting-reorder-proxy-0')),
      );
      expect(_shadowsOf(dec), anyOf(isNull, isEmpty));
      final shape = dec!.shape as RoundedSuperellipseBorder;
      expect(shape.side.width, closeTo(1.0, 0.01));
    });
  });

  group('R34-B1 ScriptingToastBanner status micro-dot', () {
    for (final brightness in brightnesses) {
      for (final tier in tiers) {
        testWidgets(
            'clears glow in dark/solid and keeps restrained halo in light glass ($brightness, $tier)',
            (tester) async {
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              tier: tier,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final tone in ScriptingToastTone.values)
                    ScriptingToastBanner(
                      message: tone.name,
                      tone: tone,
                      tier: tier,
                    ),
                ],
              ),
            ),
          );
          await tester.pump();

          final expectNoShadow =
              brightness == Brightness.dark || tier == GrassBagGlassTier.solid;
          for (final tone in ScriptingToastTone.values) {
            final dotFinder =
                find.byKey(ValueKey('scripting-toast-dot-${tone.name}'));
            expect(dotFinder, findsOneWidget);
            final container = tester.widget<Container>(dotFinder);
            final dec = container.decoration as ShapeDecoration;
            if (expectNoShadow) {
              expect(dec.shadows, anyOf(isNull, isEmpty));
            } else {
              expect(dec.shadows, hasLength(1));
              expect(dec.shadows!.single.blurRadius, lessThanOrEqualTo(4.0));
              expect(dec.shadows!.single.color.a, lessThanOrEqualTo(0.23));
            }
          }
        });
      }
    }

    testWidgets('clears dot glow under highContrast and reduceTransparency',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
          reduceTransparency: true,
          mqHighContrast: true,
          child: const ScriptingToastBanner(
            message: '高对比',
            tone: ScriptingToastTone.info,
            tier: GrassBagGlassTier.liquid,
          ),
        ),
      );
      await tester.pump();

      final container = tester.widget<Container>(
        find.byKey(const ValueKey('scripting-toast-dot-info')),
      );
      final dec = container.decoration as ShapeDecoration;
      expect(dec.shadows, anyOf(isNull, isEmpty));
    });
  });

  group('R34-B1 _ScriptingRealLiquidGlassSurface fallback plate', () {
    for (final brightness in brightnesses) {
      for (final tier in tiers) {
        testWidgets(
            'no-backdrop fallback clears dark/solid shadows and removes double light shadow ($brightness, $tier)',
            (tester) async {
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              tier: tier,
              child: ScriptingAudioPlayerBar(
                title: '回退底板',
                useBackdropFilter: false,
                tier: tier,
              ),
            ),
          );
          await tester.pump();

          final barFinder =
              find.byKey(const ValueKey('scripting-audio-player-bar'));
          final plateBox = find
              .descendant(
                of: barFinder,
                matching: find.byType(DecoratedBox),
              )
              .first;
          final dec = _shapeDecorationOf(tester, plateBox);
          expect(dec, isNotNull);

          final expectNoShadow =
              brightness == Brightness.dark || tier == GrassBagGlassTier.solid;
          if (expectNoShadow) {
            expect(dec!.shadows, anyOf(isNull, isEmpty));
          } else {
            expect(dec!.shadows, hasLength(1));
            expect(dec.shadows!.single.color.a, lessThanOrEqualTo(0.06));
          }

          if (tier == GrassBagGlassTier.solid) {
            expect(dec.color!.a, closeTo(1.0, 0.01));
          } else if (tier == GrassBagGlassTier.frosted) {
            expect(dec.color!.a, inInclusiveRange(0.88, 0.94));
          } else {
            expect(dec.color!.a, inInclusiveRange(0.78, 0.86));
          }
        });
      }
    }

    testWidgets(
        'solid/highContrast fallback strictly zeroes BoxShadow and uses 1.0px borderStrong',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
          mqHighContrast: true,
          child: const ScriptingAudioPlayerBar(
            title: '高对比回退',
            useBackdropFilter: false,
            tier: GrassBagGlassTier.liquid,
          ),
        ),
      );
      await tester.pump();

      final barFinder =
          find.byKey(const ValueKey('scripting-audio-player-bar'));
      final plateBox = find
          .descendant(
            of: barFinder,
            matching: find.byType(DecoratedBox),
          )
          .first;
      final dec = _shapeDecorationOf(tester, plateBox)!;
      expect(dec.shadows, anyOf(isNull, isEmpty));
      expect(dec.color!.a, closeTo(1.0, 0.01));
      final shape = dec.shape as RoundedSuperellipseBorder;
      expect(shape.side.width, closeTo(1.0, 0.01));
    });
  });
}
