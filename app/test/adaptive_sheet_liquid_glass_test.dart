import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_page_transitions.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityScope;

Widget _buildHarness({
  required GlobalKey<NavigatorState> navKey,
  required Size viewportSize,
  required Brightness brightness,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool reduceTransparency = false,
  bool highContrast = false,
  bool disableAnimations = false,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  return MaterialApp(
    navigatorKey: navKey,
    debugShowCheckedModeBanner: false,
    theme: tokens.toMaterialTheme(),
    builder: (context, child) {
      final media = MediaQuery.of(context);
      return MediaQuery(
        data: media.copyWith(
          size: viewportSize,
          highContrast: highContrast,
          disableAnimations: disableAnimations,
        ),
        child: GrassBagGlassTierScope(
          tier: tier,
          child: GlassAccessibilityScope(
            reduceTransparency: reduceTransparency,
            child: child ?? const SizedBox.shrink(),
          ),
        ),
      );
    },
    home: const Scaffold(
      body: ColoredBox(
        color: Color(0xFF1F6FEB),
        child: Center(child: Text('Active Background')),
      ),
    ),
  );
}

void _openSampleSheet(
  GlobalKey<NavigatorState> navKey, {
  GrassBagGlassTier? glassTier,
}) {
  showGrassBagPadSheet<void>(
    navKey.currentContext!,
    title: '自适应弹窗',
    glassTier: glassTier,
    builder: (_) => const Padding(
      padding: EdgeInsets.fromLTRB(20, 8, 20, 24),
      child: Text('Sheet Body Content'),
    ),
  );
}

void main() {
  const padSize = Size(1194, 834);
  const phoneSize = Size(412, 915);

  group('iPad Adaptive Sheet Liquid Glass (R15-B1)', () {
    for (final brightness in Brightness.values) {
      for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
        testWidgets(
          'no Opacity over BackdropFilter, single Fresnel rim, and TileMode.clamp ($brightness, $tier)',
          (tester) async {
            tester.view.devicePixelRatio = 1.0;
            tester.view.physicalSize = padSize;
            addTearDown(tester.view.reset);

            final navKey = GlobalKey<NavigatorState>();
            await tester.pumpWidget(
              _buildHarness(
                navKey: navKey,
                viewportSize: padSize,
                brightness: brightness,
                tier: tier,
              ),
            );
            await tester.pumpAndSettle();

            _openSampleSheet(navKey, glassTier: tier);
            // Mid-flight frame: verify zero Opacity ancestor over any BackdropFilter.
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 90));

            final midSheetFinder =
                find.byKey(const ValueKey('grassbag-pad-sheet-surface'));
            final midSheetBlurFinder = find
                .descendant(
                  of: midSheetFinder,
                  matching: find.byType(BackdropFilter),
                )
                .first;
            expect(midSheetBlurFinder, findsOneWidget);
            expect(
              find.ancestor(
                of: midSheetBlurFinder,
                matching: find.byType(Opacity),
              ),
              findsNothing,
              reason:
                  'iPad sheet BackdropFilter must not be wrapped by Opacity mid-flight',
            );

            // Settle and verify exact blur sigma, TileMode.clamp, and single border.
            await tester.pumpAndSettle();

            final expectedSheetSigma =
                tier == GrassBagGlassTier.liquid ? 30.0 : 24.0;
            final scrimBlur = tester
                .widgetList<BackdropFilter>(find.byType(BackdropFilter))
                .first;
            expect(
              scrimBlur.filter,
              equals(
                ui.ImageFilter.blur(
                  sigmaX: 10.0,
                  sigmaY: 10.0,
                  tileMode: ui.TileMode.clamp,
                ),
              ),
            );

            final sheetBlur = tester.widget<BackdropFilter>(midSheetBlurFinder);
            expect(
              sheetBlur.filter,
              equals(
                ui.ImageFilter.blur(
                  sigmaX: expectedSheetSigma,
                  sigmaY: expectedSheetSigma,
                  tileMode: ui.TileMode.clamp,
                ),
              ),
            );
            expect(
              find.ancestor(
                of: midSheetBlurFinder,
                matching: find.byType(Opacity),
              ),
              findsNothing,
            );

            final outerDeco = tester
                .widget<DecoratedBox>(
                  find.byKey(const ValueKey('grassbag-pad-sheet-outer-deco')),
                )
                .decoration as ShapeDecoration;
            final outerShape = outerDeco.shape as RoundedSuperellipseBorder;
            expect(
              outerShape.side,
              equals(BorderSide.none),
              reason:
                  'Outer DecoratedBox must not duplicate the 0.5px rim drawn by GrassBagFresnelGlassSurface',
            );
            if (brightness == Brightness.dark) {
              expect(outerDeco.shadows, isNull);
            } else {
              expect(outerDeco.shadows, isNotEmpty);
            }

            final fresnelFinder = find
                .descendant(
                  of: midSheetBlurFinder,
                  matching: find.byType(GrassBagFresnelGlassSurface),
                )
                .first;
            expect(fresnelFinder, findsOneWidget);
            final fresnel =
                tester.widget<GrassBagFresnelGlassSurface>(fresnelFinder);
            expect(fresnel.elevated, isFalse);
            expect(fresnel.paintTopSheen, isFalse);
            expect(fresnel.tintColor, isNotNull);
            expect(fresnel.tintColor!.a, lessThan(1.0));
          },
        );
      }
    }

    for (final mode in ['reduceTransparency', 'highContrast', 'solid']) {
      testWidgets('iPad degrades cleanly to solid surface under $mode', (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = padSize;
        addTearDown(tester.view.reset);

        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          _buildHarness(
            navKey: navKey,
            viewportSize: padSize,
            brightness: Brightness.dark,
            tier: mode == 'solid'
                ? GrassBagGlassTier.solid
                : GrassBagGlassTier.liquid,
            reduceTransparency: mode == 'reduceTransparency',
            highContrast: mode == 'highContrast',
          ),
        );
        await tester.pumpAndSettle();

        _openSampleSheet(
          navKey,
          glassTier: mode == 'solid'
              ? GrassBagGlassTier.solid
              : GrassBagGlassTier.liquid,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));

        // Solid degradation path still fades cleanly with Opacity and has zero BackdropFilter.
        expect(find.byType(BackdropFilter), findsNothing);
        expect(
          find.ancestor(
            of: find.byKey(const ValueKey('grassbag-pad-sheet-surface')),
            matching: find.byType(Opacity),
          ),
          findsOneWidget,
        );

        await tester.pumpAndSettle();
        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
        final outerDeco = tester
            .widget<DecoratedBox>(
              find.byKey(const ValueKey('grassbag-pad-sheet-outer-deco')),
            )
            .decoration as ShapeDecoration;
        expect(outerDeco.color, equals(tokens.cardSolid));
        final outerShape = outerDeco.shape as RoundedSuperellipseBorder;
        expect(
          outerShape.side.width,
          equals(mode == 'highContrast' ? 1.0 : 0.5),
        );
      });
    }
  });

  group('Phone Adaptive Sheet Liquid Glass (R15-B1)', () {
    for (final brightness in Brightness.values) {
      testWidgets(
        'renders ClipRSuperellipse + BackdropFilter(sigma: 24, clamp) + Fresnel glass ($brightness)',
        (tester) async {
          tester.view.devicePixelRatio = 1.0;
          tester.view.physicalSize = phoneSize;
          addTearDown(tester.view.reset);

          final navKey = GlobalKey<NavigatorState>();
          await tester.pumpWidget(
            _buildHarness(
              navKey: navKey,
              viewportSize: phoneSize,
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
            ),
          );
          await tester.pumpAndSettle();

          _openSampleSheet(navKey, glassTier: GrassBagGlassTier.liquid);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 90));

          final sheetFinder =
              find.byKey(const ValueKey('grassbag-pad-sheet-surface'));
          expect(tester.widget(sheetFinder), isA<ClipRSuperellipse>());

          final sheetBlurFinder = find
              .descendant(
                of: sheetFinder,
                matching: find.byType(BackdropFilter),
              )
              .first;
          expect(sheetBlurFinder, findsOneWidget);
          expect(
            find.ancestor(
              of: sheetBlurFinder,
              matching: find.byType(Opacity),
            ),
            findsNothing,
            reason:
                'Phone sheet BackdropFilter must not be wrapped by Opacity mid-flight',
          );

          await tester.pumpAndSettle();
          final sheetBlur = tester.widget<BackdropFilter>(sheetBlurFinder);
          expect(
            sheetBlur.filter,
            equals(
              ui.ImageFilter.blur(
                sigmaX: 24.0,
                sigmaY: 24.0,
                tileMode: ui.TileMode.clamp,
              ),
            ),
          );

          final scrimBlur = tester
              .widgetList<BackdropFilter>(find.byType(BackdropFilter))
              .first;
          expect(
            scrimBlur.filter,
            equals(
              ui.ImageFilter.blur(
                sigmaX: 10.0,
                sigmaY: 10.0,
                tileMode: ui.TileMode.clamp,
              ),
            ),
          );

          final fresnelFinder = find
              .descendant(
                of: sheetBlurFinder,
                matching: find.byType(GrassBagFresnelGlassSurface),
              )
              .first;
          expect(fresnelFinder, findsOneWidget);
          final fresnel =
              tester.widget<GrassBagFresnelGlassSurface>(fresnelFinder);
          expect(fresnel.elevated, isFalse);
          expect(fresnel.paintTopSheen, isFalse);
          expect(fresnel.borderRadius, equals(26.0));
          expect(fresnel.tintColor, isNotNull);
          expect(fresnel.tintColor!.a, lessThan(1.0));
        },
      );
    }

    testWidgets(
      'Phone reduceMotion still avoids Opacity wrapping BackdropFilter',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = phoneSize;
        addTearDown(tester.view.reset);

        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          _buildHarness(
            navKey: navKey,
            viewportSize: phoneSize,
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            disableAnimations: true,
          ),
        );
        await tester.pumpAndSettle();

        _openSampleSheet(navKey, glassTier: GrassBagGlassTier.liquid);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 90));

        final sheetBlurFinder = find
            .descendant(
              of: find.byKey(const ValueKey('grassbag-pad-sheet-surface')),
              matching: find.byType(BackdropFilter),
            )
            .first;
        expect(sheetBlurFinder, findsOneWidget);
        expect(
          find.ancestor(
            of: sheetBlurFinder,
            matching: find.byType(Opacity),
          ),
          findsNothing,
        );
      },
    );

    for (final mode in ['reduceTransparency', 'highContrast', 'solid']) {
      testWidgets('Phone degrades cleanly to solid surface under $mode', (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = phoneSize;
        addTearDown(tester.view.reset);

        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          _buildHarness(
            navKey: navKey,
            viewportSize: phoneSize,
            brightness: Brightness.light,
            tier: mode == 'solid'
                ? GrassBagGlassTier.solid
                : GrassBagGlassTier.liquid,
            reduceTransparency: mode == 'reduceTransparency',
            highContrast: mode == 'highContrast',
          ),
        );
        await tester.pumpAndSettle();

        _openSampleSheet(
          navKey,
          glassTier: mode == 'solid'
              ? GrassBagGlassTier.solid
              : GrassBagGlassTier.liquid,
        );
        await tester.pumpAndSettle();

        expect(find.byType(BackdropFilter), findsNothing);
        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
        final surface = tester.widget<DecoratedBox>(
          find.byKey(const ValueKey('grassbag-pad-sheet-surface')),
        );
        final deco = surface.decoration as ShapeDecoration;
        expect(deco.color, equals(tokens.cardSolid));
        final shape = deco.shape as RoundedSuperellipseBorder;
        expect(
          shape.side.width,
          equals(mode == 'highContrast' ? 1.0 : 0.5),
        );
      });
    }
  });
}
