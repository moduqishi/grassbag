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
  required Widget child,
  double width = 375,
  double height = 660,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  return ProviderScope(
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: tokens.toMaterialTheme(),
        builder: (context, inner) {
          final media = MediaQuery.of(context);
          return MediaQuery(
            data: media.copyWith(highContrast: highContrast),
            child: GrassBagGlassTierScope(
              tier: tier,
              child: GlassAccessibilityScope(
                reduceTransparency: reduceTransparency,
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
    bool expectSolid,
  })>[
    (
      label: 'liquid',
      tier: GrassBagGlassTier.liquid,
      reduceTransparency: false,
      highContrast: false,
      expectSolid: false,
    ),
    (
      label: 'frosted',
      tier: GrassBagGlassTier.frosted,
      reduceTransparency: false,
      highContrast: false,
      expectSolid: false,
    ),
    (
      label: 'solid',
      tier: GrassBagGlassTier.solid,
      reduceTransparency: false,
      highContrast: false,
      expectSolid: true,
    ),
    (
      label: 'reduceTransparency',
      tier: GrassBagGlassTier.liquid,
      reduceTransparency: true,
      highContrast: false,
      expectSolid: true,
    ),
    (
      label: 'highContrast',
      tier: GrassBagGlassTier.liquid,
      reduceTransparency: false,
      highContrast: true,
      expectSolid: true,
    ),
  ];

  group('LivePortPreviewSheet R19-B2 single-layer liquid glass invariants', () {
    for (final brightness in Brightness.values) {
      for (final mode in modes) {
        for (final inspectActive in [false, true]) {
          testWidgets(
            'zero colored shadow and zero double-border (${brightness.name} / ${mode.label} / inspect=$inspectActive)',
            (tester) async {
              final tokens = GrassBagTokens.resolve(
                GrassBagAccent.teal,
                brightness,
              );
              final fakeCtrl = _FakeLivePortWebViewController();

              await tester.pumpWidget(
                _wrapHarness(
                  brightness: brightness,
                  tier: mode.tier,
                  reduceTransparency: mode.reduceTransparency,
                  highContrast: mode.highContrast,
                  child: LivePortPreviewBody(
                    debugSkipInitialScan: true,
                    debugInitialScanning: false,
                    debugInitialActivePort: 5173,
                    debugInitialPorts: const [
                      {'port': 5173, 'frameworkHint': 'Vite'},
                      {'port': 3000, 'frameworkHint': 'Next.js'},
                    ],
                    debugInitialInspectMode: inspectActive,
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

              // Never wrap the preview frame in a foregroundDecoration border.
              final frameBox = tester.widget<DecoratedBox>(frameFinder);
              expect(frameBox.position, DecorationPosition.background);
              expect(
                find.ancestor(
                  of: frameFinder,
                  matching: find.byType(AnimatedContainer),
                ),
                findsNothing,
              );
              expect(
                find.descendant(
                  of: frameFinder,
                  matching: find.byWidgetPredicate(
                    (w) =>
                        w is DecoratedBox &&
                        w.position == DecorationPosition.foreground,
                  ),
                ),
                findsNothing,
              );

              // Frame itself uses RoundedSuperellipseBorder with zero shadows
              // and zero background border (single-layer boundary lives in
              // foregroundPainter so an opaque WebView never occludes it).
              final frameDeco = frameBox.decoration as ShapeDecoration;
              expect(frameDeco.shadows, anyOf(isNull, isEmpty));
              expect(frameDeco.shape, isA<RoundedSuperellipseBorder>());
              final rse = frameDeco.shape as RoundedSuperellipseBorder;
              expect(rse.borderRadius, BorderRadius.circular(18));
              expect(rse.side, BorderSide.none);

              // Constant-depth CustomPaint directly inside the frame.
              final framePaint = tester.widget<CustomPaint>(
                find.descendant(
                  of: frameFinder,
                  matching: find.byType(CustomPaint),
                ).first,
              );

              if (mode.highContrast) {
                expect(
                  framePaint.foregroundPainter,
                  isA<PreviewFrameBorderPainter>(),
                );
                final painter =
                    framePaint.foregroundPainter! as PreviewFrameBorderPainter;
                expect(painter.borderRadius, 18);
                expect(painter.side.width, closeTo(1.1, 0.001));
                expect(
                  painter.side.color,
                  inspectActive ? tokens.ok : tokens.sepStrong,
                );
              } else if (inspectActive) {
                expect(
                  framePaint.foregroundPainter,
                  isA<PreviewFrameBorderPainter>(),
                );
                final painter =
                    framePaint.foregroundPainter! as PreviewFrameBorderPainter;
                expect(painter.borderRadius, 18);
                expect(painter.side, isNot(BorderSide.none));
                expect(painter.side.width, lessThanOrEqualTo(1.0));
                expect(painter.side.width, greaterThan(0.0));
                // Semantic border uses restrained alpha rather than a heavy 1.4px hard frame.
                expect(
                  painter.side.color.toARGB32() & 0x00FFFFFF,
                  tokens.ok.toARGB32() & 0x00FFFFFF,
                );
              } else if (mode.expectSolid) {
                expect(
                  framePaint.foregroundPainter,
                  isA<PreviewFrameBorderPainter>(),
                );
                final painter =
                    framePaint.foregroundPainter! as PreviewFrameBorderPainter;
                expect(painter.borderRadius, 18);
                expect(painter.side.width, closeTo(0.55, 0.001));
              } else {
                // Liquid / Frosted idle: single Fresnel rim, zero BorderSide stacking.
                expect(
                  framePaint.foregroundPainter,
                  isA<GrassBagFresnelRimPainter>(),
                );
              }

              // Strictly zero shadows anywhere inside the preview frame.
              _expectNoColoredOrOuterShadows(
                tester,
                frameFinder,
                forbidAnyShadow: true,
              );
              // Zero visible colored/outer/spread shadows anywhere in the entire body.
              _expectNoColoredOrOuterShadows(
                tester,
                find.byType(LivePortPreviewBody),
              );

              if (inspectActive) {
                // Status pill uses single-layer GrassBagFresnelGlassSurface.
                final pillFinder =
                    find.byKey(const ValueKey('live-port-inspect-pill'));
                expect(pillFinder, findsOneWidget);
                final pill =
                    tester.widget<GrassBagFresnelGlassSurface>(pillFinder);
                expect(pill.isPill, isTrue);
                expect(pill.innerWell, isTrue);
                expect(pill.paintTopSheen, isFalse);
                if (mode.expectSolid) {
                  expect(pill.tintColor, tokens.cardSolid);
                }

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
      'toggling inspect mode preserves preview subtree identity without remounting',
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

        await tester.tap(find.text('点选元素修 Bug'));
        await tester.pump();

        final statusAfter = tester.element(find.text('已连接预览 :5173'));
        expect(identical(statusBefore, statusAfter), isTrue);
        expect(
          find.byKey(const ValueKey('live-port-inspect-pill')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });
}
