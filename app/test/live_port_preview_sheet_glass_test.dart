import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/live_port_preview_sheet.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

class _FakeLivePortWebViewController implements WebViewController {
  @override
  Future<void> removeJavaScriptChannel(String name) => Future<void>.value();

  @override
  Future<void> loadRequest(
    Uri uri, {
    LoadRequestMethod method = LoadRequestMethod.get,
    Map<String, String> headers = const <String, String>{},
    Uint8List? body,
  }) =>
      Future<void>.value();

  @override
  Future<void> reload() => Future<void>.value();

  @override
  Future<void> runJavaScript(String js) => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _wrapHarness({
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required bool reduceTransparency,
  required bool highContrast,
  bool disableAnimations = false,
  required Widget child,
  double width = 375,
  double height = 660,
}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  return ProviderScope(
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: tokens.toMaterialTheme(),
        builder: (context, inner) {
          final media = MediaQuery.of(context);
          return MediaQuery(
            data: media.copyWith(
              highContrast: highContrast,
              disableAnimations: disableAnimations,
            ),
            child: GrassBagGlassTierScope(
              tier: tier,
              child: GlassAccessibilityScope(
                reduceTransparency: reduceTransparency,
                reduceMotion: disableAnimations,
                child: inner ?? const SizedBox.shrink(),
              ),
            ),
          );
        },
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: width,
              height: height,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                child: child,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

List<BoxShadow> _extractShadows(Decoration decoration) {
  if (decoration is BoxDecoration) {
    return decoration.boxShadow ?? const <BoxShadow>[];
  }
  if (decoration is ShapeDecoration) {
    return decoration.shadows ?? const <BoxShadow>[];
  }
  return const <BoxShadow>[];
}

void _expectNoColoredOrOuterShadows(
  WidgetTester tester,
  Finder scope, {
  bool forbidAnyShadow = false,
}) {
  final boxes = tester.widgetList<DecoratedBox>(
    find.descendant(of: scope, matching: find.byType(DecoratedBox)),
  );
  for (final box in boxes) {
    final shadows = _extractShadows(box.decoration);
    if (forbidAnyShadow) {
      expect(
        shadows,
        isEmpty,
        reason: 'Unexpected BoxShadow inside preview frame: $shadows',
      );
      continue;
    }
    for (final s in shadows) {
      if (s.color.a == 0.0) continue;
      expect(
        s.blurStyle,
        isNot(BlurStyle.outer),
        reason: 'Unexpected visible BlurStyle.outer shadow: $s',
      );
      expect(
        s.spreadRadius,
        lessThanOrEqualTo(0.0),
        reason: 'Unexpected visible spread shadow: $s',
      );
      final c = s.color;
      final isNeutral =
          (c.r - c.g).abs() < 0.04 && (c.g - c.b).abs() < 0.04;
      expect(
        isNeutral,
        isTrue,
        reason: 'Unexpected colored dirty shadow/glow: $s',
      );
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(const {});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  tearDown(() {
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  final modes = <({
    String label,
    GrassBagGlassTier tier,
    bool reduceTransparency,
    bool highContrast,
    bool disableAnimations,
    bool expectSolid,
  })>[
    (
      label: 'liquid',
      tier: GrassBagGlassTier.liquid,
      reduceTransparency: false,
      highContrast: false,
      disableAnimations: false,
      expectSolid: false,
    ),
    (
      label: 'frosted',
      tier: GrassBagGlassTier.frosted,
      reduceTransparency: false,
      highContrast: false,
      disableAnimations: false,
      expectSolid: false,
    ),
    (
      label: 'solid',
      tier: GrassBagGlassTier.solid,
      reduceTransparency: false,
      highContrast: false,
      disableAnimations: false,
      expectSolid: true,
    ),
    (
      label: 'reduceTransparency',
      tier: GrassBagGlassTier.liquid,
      reduceTransparency: true,
      highContrast: false,
      disableAnimations: false,
      expectSolid: true,
    ),
    (
      label: 'highContrast',
      tier: GrassBagGlassTier.liquid,
      reduceTransparency: false,
      highContrast: true,
      disableAnimations: false,
      expectSolid: true,
    ),
    (
      label: 'highContrast+disableAnimations',
      tier: GrassBagGlassTier.liquid,
      reduceTransparency: false,
      highContrast: true,
      disableAnimations: true,
      expectSolid: true,
    ),
    (
      label: 'liquid+disableAnimations',
      tier: GrassBagGlassTier.liquid,
      reduceTransparency: false,
      highContrast: false,
      disableAnimations: true,
      expectSolid: false,
    ),
  ];

  void expectFresnelSurfaceTier(
    WidgetTester tester,
    Finder finder, {
    required GrassBagTokens tokens,
    required bool expectOpaque,
    required bool highContrast,
    required Color expectedTint,
  }) {
    expect(finder, findsOneWidget);
    final surface = tester.widget<GrassBagFresnelGlassSurface>(
      finder.evaluate().first.widget is GrassBagFresnelGlassSurface
          ? finder
          : find.descendant(
              of: finder,
              matching: find.byType(GrassBagFresnelGlassSurface),
            ).first,
    );
    expect(surface.tintColor, expectedTint);
    if (expectOpaque) {
      expect(surface.tintColor?.a, closeTo(1.0, 0.001));
    }

    final decoFinder = find
        .descendant(of: finder, matching: find.byType(DecoratedBox))
        .first;
    final decoBox = tester.widget<DecoratedBox>(decoFinder);
    final shapeDeco = decoBox.decoration as ShapeDecoration;
    if (highContrast) {
      final shape = shapeDeco.shape;
      final BorderSide side = shape is RoundedSuperellipseBorder
          ? shape.side
          : shape is StadiumBorder
              ? shape.side
              : (shape as CircleBorder).side;
      expect(side.color, tokens.sepStrong);
      expect(side.width, closeTo(1.1, 0.001));
    }

    final paint = tester.widget<CustomPaint>(
      find.descendant(of: decoFinder, matching: find.byType(CustomPaint)).first,
    );
    if (expectOpaque) {
      expect(paint.foregroundPainter, isNull);
    } else {
      expect(paint.foregroundPainter, isA<GrassBagFresnelRimPainter>());
    }
  }

  group('LivePortPreviewSheet iOS 27 Safari liquid glass invariants', () {
    for (final brightness in Brightness.values) {
      for (final mode in modes) {
        for (final inspectActive in [false, true]) {
          testWidgets(
            'unified materials, concentric rim & zero harsh chrome (${brightness.name} / ${mode.label} / inspect=$inspectActive)',
            (tester) async {
              final tokens = GrassBagTokens.resolve(
                GrassBagAccent.teal,
                brightness,
                highContrast: mode.highContrast,
              );
              final fakeCtrl = _FakeLivePortWebViewController();

              await tester.pumpWidget(
                _wrapHarness(
                  brightness: brightness,
                  tier: mode.tier,
                  reduceTransparency: mode.reduceTransparency,
                  highContrast: mode.highContrast,
                  disableAnimations: mode.disableAnimations,
                  child: LivePortPreviewBody(
                    debugSkipInitialScan: true,
                    debugInitialScanning: false,
                    debugInitialActivePort: 5173,
                    debugInitialPorts: const [
                      {'port': 5173, 'frameworkHint': 'Vite'},
                      {'port': 3000, 'frameworkHint': 'Next.js'},
                    ],
                    debugInitialInspectMode: inspectActive,
                    debugInitialLoading: true,
                    debugInitialCapturedErrors: const [
                      'TypeError: Cannot read properties of undefined',
                    ],
                    debugWebViewController: fakeCtrl,
                    debugShowWebViewPlaceholder: true,
                  ),
                ),
              );
              await tester.pump();
              expect(tester.takeException(), isNull);

              final frameFinder =
                  find.byKey(const ValueKey('live-port-preview-frame'));
              expect(frameFinder, findsOneWidget);

              // Single-layer concentric 22pt superellipse viewport, zero outer border stacking.
              final frameBox = tester.widget<DecoratedBox>(frameFinder);
              expect(frameBox.position, DecorationPosition.background);
              expect(
                find.ancestor(
                  of: frameFinder,
                  matching: find.byType(AnimatedContainer),
                ),
                findsNothing,
              );
              final frameDeco = frameBox.decoration as ShapeDecoration;
              expect(frameDeco.shadows, anyOf(isNull, isEmpty));
              expect(
                frameDeco.color,
                mode.expectSolid
                    ? tokens.bgSolid
                    : tokens.bgSolid.withValues(
                        alpha: tokens.isDark ? 0.74 : 0.68,
                      ),
              );
              if (mode.expectSolid) {
                expect(frameDeco.color?.a, closeTo(1.0, 0.001));
              }
              expect(frameDeco.shape, isA<RoundedSuperellipseBorder>());
              final rse = frameDeco.shape as RoundedSuperellipseBorder;
              expect(rse.borderRadius, BorderRadius.circular(22));
              expect(rse.side, BorderSide.none);

              // Never draw a harsh green border around the entire preview frame.
              final framePaint = tester.widget<CustomPaint>(
                find
                    .descendant(
                      of: frameFinder,
                      matching: find.byType(CustomPaint),
                    )
                    .first,
              );
              if (mode.highContrast) {
                expect(
                  framePaint.foregroundPainter,
                  isA<PreviewFrameBorderPainter>(),
                );
                final painter =
                    framePaint.foregroundPainter! as PreviewFrameBorderPainter;
                expect(painter.borderRadius, 22);
                expect(painter.side.width, closeTo(1.1, 0.001));
                expect(painter.side.color, tokens.sepStrong);
              } else if (mode.expectSolid) {
                expect(
                  framePaint.foregroundPainter,
                  isA<PreviewFrameBorderPainter>(),
                );
                final painter =
                    framePaint.foregroundPainter! as PreviewFrameBorderPainter;
                expect(painter.borderRadius, 22);
                expect(painter.side.width, closeTo(0.55, 0.001));
              } else {
                expect(
                  framePaint.foregroundPainter,
                  isA<GrassBagFresnelRimPainter>(),
                );
              }

              // Placeholder canvas uses tokens.bgSolid (no hardcoded dark/light gray).
              final placeholderBoxes = tester.widgetList<ColoredBox>(
                find.descendant(
                  of: frameFinder,
                  matching: find.byType(ColoredBox),
                ),
              );
              expect(
                placeholderBoxes.any((b) => b.color == tokens.bgSolid),
                isTrue,
              );

              // Unified Safari address capsule obeys semantic tint & opaque-tier contract.
              final toolbarFinder =
                  find.byKey(const ValueKey('live-port-toolbar'));
              expectFresnelSurfaceTier(
                tester,
                toolbarFinder,
                tokens: tokens,
                expectOpaque: mode.expectSolid,
                highContrast: mode.highContrast,
                expectedTint:
                    mode.expectSolid ? tokens.cardSolid : tokens.fill1,
              );

              // Detached circular toolbar icon buttons obey opaque-tier contract.
              final iconButtonSurfaces = find.byWidgetPredicate(
                (w) => w is GrassBagFresnelGlassSurface && w.isCircle,
              );
              expect(iconButtonSurfaces, findsNWidgets(2));
              for (var i = 0; i < 2; i++) {
                expectFresnelSurfaceTier(
                  tester,
                  iconButtonSurfaces.at(i),
                  tokens: tokens,
                  expectOpaque: mode.expectSolid,
                  highContrast: mode.highContrast,
                  expectedTint: mode.expectSolid
                      ? Color.alphaBlend(tokens.fill1, tokens.cardSolid)
                      : tokens.fill1,
                );
              }

              // Top-edge Safari loading progress bar never overlaps centered content
              // and respects disableAnimations / reduceMotion.
              final loadingBarFinder =
                  find.byKey(const ValueKey('live-port-loading-bar'));
              expect(loadingBarFinder, findsOneWidget);
              final barRect = tester.getRect(loadingBarFinder);
              final frameRect = tester.getRect(frameFinder);
              expect(barRect.top, closeTo(frameRect.top, 1.0));
              expect(barRect.height, closeTo(2.5, 0.2));
              expect(
                find.descendant(
                  of: loadingBarFinder,
                  matching: find.byType(FractionallySizedBox),
                ),
                mode.disableAnimations ? findsOneWidget : findsNothing,
              );

              // Floating Liquid Glass bottom action capsule (replaces chunky blue/red slabs).
              final bottomBarFinder =
                  find.byKey(const ValueKey('live-port-bottom-bar'));
              final expectedFloatingTint = mode.expectSolid
                  ? tokens.cardSolid
                  : tokens.cardSolid.withValues(
                      alpha: tokens.isDark
                          ? (mode.tier == GrassBagGlassTier.frosted ? 0.78 : 0.62)
                          : (mode.tier == GrassBagGlassTier.frosted ? 0.84 : 0.72),
                    );
              expectFresnelSurfaceTier(
                tester,
                bottomBarFinder,
                tokens: tokens,
                expectOpaque: mode.expectSolid,
                highContrast: mode.highContrast,
                expectedTint: expectedFloatingTint,
              );
              expect(
                find.descendant(
                  of: bottomBarFinder,
                  matching: find.byType(BackdropFilter),
                ),
                mode.expectSolid ? findsNothing : findsOneWidget,
              );
              expect(
                find.byKey(const ValueKey('live-port-inspect-action')),
                findsOneWidget,
              );
              expect(
                find.byKey(const ValueKey('live-port-errors-action')),
                findsOneWidget,
              );

              // Strictly zero shadows inside preview frame & zero colored/outer shadows overall.
              _expectNoColoredOrOuterShadows(
                tester,
                frameFinder,
                forbidAnyShadow: true,
              );
              _expectNoColoredOrOuterShadows(
                tester,
                find.byType(LivePortPreviewBody),
              );

              if (inspectActive) {
                final pillFinder =
                    find.byKey(const ValueKey('live-port-inspect-pill'));
                expectFresnelSurfaceTier(
                  tester,
                  pillFinder,
                  tokens: tokens,
                  expectOpaque: mode.expectSolid,
                  highContrast: mode.highContrast,
                  expectedTint: expectedFloatingTint,
                );
                expect(
                  find.descendant(
                    of: pillFinder,
                    matching: find.byType(BackdropFilter),
                  ),
                  mode.expectSolid ? findsNothing : findsOneWidget,
                );

                // Inspect pill sits cleanly below the top loading bar.
                final pillRect = tester.getRect(pillFinder);
                expect(pillRect.top, greaterThan(barRect.bottom + 6));

                // Indicator dot is crisp solid circle with zero neon BoxShadow glow.
                final dotFinder =
                    find.byKey(const ValueKey('live-port-inspect-dot'));
                expect(dotFinder, findsOneWidget);
                final dotContainer = tester.widget<Container>(dotFinder);
                final dotDeco = dotContainer.decoration as BoxDecoration;
                expect(dotDeco.shape, BoxShape.circle);
                expect(dotDeco.color, tokens.ok);
                expect(dotDeco.boxShadow, anyOf(isNull, isEmpty));
              } else {
                expect(
                  find.byKey(const ValueKey('live-port-inspect-pill')),
                  findsNothing,
                );
                expect(
                  find.byKey(const ValueKey('live-port-inspect-dot')),
                  findsNothing,
                );
              }
            },
          );
        }
      }
    }

    testWidgets(
      'toggling inspect mode preserves preview subtree identity and dismisses via HUD button',
      (tester) async {
        final fakeCtrl = _FakeLivePortWebViewController();
        await tester.pumpWidget(
          _wrapHarness(
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            reduceTransparency: false,
            highContrast: false,
            child: LivePortPreviewBody(
              debugSkipInitialScan: true,
              debugInitialScanning: false,
              debugInitialActivePort: 5173,
              debugWebViewController: fakeCtrl,
              debugShowWebViewPlaceholder: true,
            ),
          ),
        );
        await tester.pump();

        final statusBefore = tester.element(find.text('已连接预览 :5173'));

        await tester.tap(find.byKey(const ValueKey('live-port-inspect-action')));
        await tester.pump();

        final statusAfter = tester.element(find.text('已连接预览 :5173'));
        expect(identical(statusBefore, statusAfter), isTrue);
        expect(
          find.byKey(const ValueKey('live-port-inspect-pill')),
          findsOneWidget,
        );

        await tester.tap(find.bySemanticsLabel('退出点选').first);
        await tester.pump();
        expect(
          find.byKey(const ValueKey('live-port-inspect-pill')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });
}
