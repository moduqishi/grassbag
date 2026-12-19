import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/settings/phone_control_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestR31PhoneController extends GrassBagController {
  _TestR31PhoneController(
    GrassBagAppState Function(GrassBagAppState base) configure,
  ) : super() {
    state = configure(state);
  }

  @override
  Future<bool> refreshPermissionsOnly({bool forceProbeAdb = false}) async => true;
}

ShapeDecoration _shapeDecorationOf(WidgetTester tester, Key key) {
  final container = tester.widget<Container>(find.byKey(key));
  expect(container.decoration, isA<ShapeDecoration>());
  return container.decoration! as ShapeDecoration;
}

List<GrassBagFresnelRimPainter> _fresnelPaintersInPreview(WidgetTester tester) {
  final customPaints = tester.widgetList<CustomPaint>(
    find.descendant(
      of: find.byKey(const ValueKey('phone-control-overlay-preview')),
      matching: find.byType(CustomPaint),
    ),
  );
  return [
    for (final cp in customPaints)
      if (cp.foregroundPainter is GrassBagFresnelRimPainter)
        cp.foregroundPainter! as GrassBagFresnelRimPainter,
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  Future<void> pumpPhoneControl(
    WidgetTester tester, {
    required Brightness brightness,
    required GrassBagGlassTier tier,
    GrassBagAccent accent = GrassBagAccent.teal,
    bool glowEnabled = true,
    bool isListening = false,
    bool isStopped = false,
    bool highContrast = false,
  }) async {
    tester.view.physicalSize = const Size(430 * 2, 760 * 2);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _TestR31PhoneController(
      (base) => base.copyWith(
        glassTier: tier,
        connectionPhase: ConnectionPhase.connected,
        activeSessionId: 'sess-r31-b2',
        phoneLiveActive: true,
        phoneLivePaused: false,
        phoneSupplementInputActive: isListening,
        phoneLiveApp: '美团外卖',
        phoneLiveAction: '正在筛选「评分 4.8+」店铺',
        phoneLiveSteps: 3,
        phoneShowEdgeAurora: glowEnabled,
        phoneShowGestureFx: true,
        emergencyStopped: isStopped,
        nativePermissions: const NativePermissionsStatus(
          accessibilityEnabled: true,
          overlayGranted: true,
          batteryOptIgnored: true,
        ),
      ),
    );
    final tokens = GrassBagTokens.resolve(accent, brightness);
    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        overrides: [appProvider.overrideWith((_) => ctrl)],
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: tokens.toMaterialTheme(),
          home: MediaQuery(
            data: MediaQueryData(
              size: const Size(430, 760),
              devicePixelRatio: 2.0,
              highContrast: highContrast,
            ),
            child: GrassBagGlassTierScope(
              tier: tier,
              child: const Scaffold(
                body: GrassBagGlassPage(
                  child: SingleChildScrollView(
                    padding: EdgeInsets.all(16),
                    child: PhoneControlView(isAndroidOverride: true),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  group('R31-B2 PhoneControlView overlay preview liquid glass polish', () {
    test('source removes hardcoded cold blue-gray slabs and legacy 0x0E1E32/0x0E223A colors', () {
      final src = File('lib/ui/settings/phone_control_view.dart').readAsStringSync();
      final start = src.indexOf('class _OverlayLivePreviewStrip');
      final end = src.indexOf('class _MiniEdgeAuroraPainter');
      expect(start, greaterThan(0));
      expect(end, greaterThan(start));
      final block = src.substring(start, end);

      for (final forbidden in const [
        '0xFF192434',
        '0xFF141E2B',
        '0xFF1E2735',
        '0xFF19222E',
        '0xFFE9F2FC',
        '0xFFDFECF9',
        '0xFFECF2F8',
        '0xFFE5EEF6',
        '0xFF2D3C52',
        '0xFF1D2838',
        '0xFF283345',
        '0xFF222C3B',
        '0xFFF6F9FC',
        '0x140E1E32',
        '0xFF0E223A',
        '0xFF0E1E32',
      ]) {
        expect(
          block.contains(forbidden),
          isFalse,
          reason: 'Overlay preview must not hardcode cold color $forbidden',
        );
      }
      expect(block.contains('GrassBagFresnelRimPainter'), isTrue);
    });

    for (final brightness in Brightness.values) {
      for (final tier in GrassBagGlassTier.values) {
        final modeLabel = brightness == Brightness.dark ? '深色' : '浅色';
        testWidgets(
          'uses GrassBagFresnelRimPainter on glass tiers and crisp theme borders on solid ($modeLabel · ${tier.name})',
          (tester) async {
            await pumpPhoneControl(
              tester,
              brightness: brightness,
              tier: tier,
              glowEnabled: false,
            );

            // Preserve all existing test anchors.
            expect(find.byKey(const ValueKey('phone-control-overlay-preview')), findsOneWidget);
            expect(find.byKey(const ValueKey('phone-control-overlay-capsule')), findsOneWidget);
            expect(find.byKey(const ValueKey('phone-control-overlay-keyboard-btn')), findsOneWidget);
            expect(find.byKey(const ValueKey('phone-control-overlay-stop-btn')), findsOneWidget);

            final capsuleDec = _shapeDecorationOf(
              tester,
              const ValueKey('phone-control-overlay-capsule'),
            );
            final capsuleBorder = capsuleDec.shape as StadiumBorder;
            final fresnelPainters = _fresnelPaintersInPreview(tester);

            if (tier == GrassBagGlassTier.solid) {
              expect(fresnelPainters, isEmpty);
              expect(capsuleDec.gradient, isNull);
              expect(capsuleDec.shadows, isNull);
              expect(capsuleDec.color!.a, closeTo(1.0, 0.001));
              expect(capsuleBorder.side, isNot(equals(BorderSide.none)));
            } else {
              // Both outer viewport (with glow off) and inner capsule delegate rim to Fresnel painter.
              expect(fresnelPainters.length, greaterThanOrEqualTo(2));
              expect(capsuleBorder.side, equals(BorderSide.none));
              expect(capsuleDec.gradient, isA<LinearGradient>());
              expect(capsuleDec.shadows, isNotEmpty);
              // Ensure light mode capsule does not get darkened/muddy at the bottom stop.
              final grad = capsuleDec.gradient! as LinearGradient;
              for (final c in grad.colors) {
                if (brightness == Brightness.light) {
                  expect(c.computeLuminance(), greaterThan(0.85));
                } else {
                  expect(c.computeLuminance(), greaterThan(0.02));
                }
              }
            }
          },
        );
      }
    }

    testWidgets('viewport gradient adapts across all GrassBagAccent palettes in dark & light modes',
        (tester) async {
      for (final brightness in Brightness.values) {
        final firstStops = <GrassBagAccent, Color>{};
        for (final accent in GrassBagAccent.values) {
          await pumpPhoneControl(
            tester,
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            accent: accent,
          );
          final previewContainer = tester.widget<Container>(
            find.descendant(
              of: find.byKey(const ValueKey('phone-control-overlay-preview')),
              matching: find.byType(Container),
            ).first,
          );
          final dec = previewContainer.decoration! as ShapeDecoration;
          final grad = dec.gradient! as LinearGradient;
          firstStops[accent] = grad.colors.first;
        }
        // Distinct palettes (e.g., moss vs amber vs teal) must produce distinct theme-harmonized fills.
        expect(firstStops[GrassBagAccent.moss], isNot(equals(firstStops[GrassBagAccent.amber])));
        expect(firstStops[GrassBagAccent.teal], isNot(equals(firstStops[GrassBagAccent.dusk])));
        expect(firstStops[GrassBagAccent.graphite], isNot(equals(firstStops[GrassBagAccent.mist])));
      }
    });

    testWidgets('high-contrast mode upgrades to crisp opaque surface with stronger borders',
        (tester) async {
      await pumpPhoneControl(
        tester,
        brightness: Brightness.dark,
        tier: GrassBagGlassTier.liquid,
        highContrast: true,
        glowEnabled: false,
      );

      expect(_fresnelPaintersInPreview(tester), isEmpty);
      final capsuleDec = _shapeDecorationOf(
        tester,
        const ValueKey('phone-control-overlay-capsule'),
      );
      expect(capsuleDec.gradient, isNull);
      expect(capsuleDec.shadows, isNull);
      final side = (capsuleDec.shape as StadiumBorder).side;
      expect(side.width, greaterThanOrEqualTo(1.0));
      expect(side, isNot(equals(BorderSide.none)));
    });
  });
}
