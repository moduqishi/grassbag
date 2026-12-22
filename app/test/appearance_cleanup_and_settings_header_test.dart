import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/android_glass_tuning.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrapAppearanceTestApp(
  Widget child, {
  required ProviderContainer container,
  Brightness brightness = Brightness.light,
}) {
  final isDark = brightness == Brightness.dark;
  final lightTokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
  final darkTokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
  return UncontrolledProviderScope(
    container: container,
    child: GrassBagGlassTierScope(
      tier: GrassBagGlassTier.liquid,
      child: LiquidGlassWidgets.wrap(
        brightnessResolver: Theme.maybeBrightnessOf,
        theme: GrassBagGlassConfig.themeDataFor(
          lightTokens,
          darkTokens,
          GrassBagGlassTier.liquid,
        ),
        child: MaterialApp(
          theme: lightTokens.toMaterialTheme(),
          darkTheme: darkTokens.toMaterialTheme(),
          themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
          home: child,
        ),
      ),
    ),
  );
}

List<String> _collectVisibleText(WidgetTester tester) {
  final out = <String>[];
  for (final widget in tester.widgetList<Text>(find.byType(Text))) {
    final data = widget.data ?? widget.textSpan?.toPlainText() ?? '';
    if (data.isNotEmpty) out.add(data);
  }
  return out;
}

void main() {
  group('Item #327 Appearance cleanup & Settings single-row header', () {
    testWidgets(
      'Appearance omits preview diorama, custom sliders, and any iOS copy in Light/Dark on both engines',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);

        for (final useKyant in [true, false]) {
          GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = useKyant;
          addTearDown(() => GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null);

          for (final brightness in [Brightness.light, Brightness.dark]) {
            final container = ProviderContainer();
            final ctrl = container.read(appProvider.notifier);
            ctrl.state = ctrl.state.copyWith(
              isDark: brightness == Brightness.dark,
              glassTier: GrassBagGlassTier.liquid,
            );

            await tester.pumpWidget(
              _wrapAppearanceTestApp(
                SettingsPage(
                  initialSection: SettingsSection.appearance,
                  onOpenWebUi: () {},
                ),
                container: container,
                brightness: brightness,
              ),
            );
            await tester.pumpAndSettle();

            // 1. No preview diorama or custom liquid glass sliders/controls.
            expect(find.byIcon(CupertinoIcons.move), findsNothing);
            expect(find.byType(GrassBagGlassSlider), findsNothing);
            for (final keyName in const [
              'glass-optical-strength-slider',
              'glass-optical-strength-label',
              'glass-optical-strength-reset',
              'glass-reference-profile',
              'glass-classic-tint',
              'glass-tint-slider',
              'glass-diffusion-slider',
              'glass-highlights-slider',
              'glass-tuning-reset',
            ]) {
              expect(find.byKey(ValueKey(keyName)), findsNothing);
            }

            // 2. Zero user-visible text containing "iOS" (case-insensitive).
            final visibleTexts = _collectVisibleText(tester);
            for (final text in visibleTexts) {
              expect(
                text.toLowerCase().contains('ios'),
                isFalse,
                reason: 'Appearance UI must never display "iOS" text, found: "$text"',
              );
            }

            // 3. Core appearance controls remain cleanly present and interactive.
            expect(find.byKey(const ValueKey('appearance-glass-tier-control')), findsOneWidget);
            expect(find.text('界面材质'), findsOneWidget);
            expect(find.text('液态玻璃'), findsOneWidget);
            expect(find.text('磨砂'), findsOneWidget);
            expect(find.text('纯色'), findsOneWidget);
            expect(find.text('深色模式'), findsOneWidget);
            expect(find.text('触感反馈'), findsOneWidget);
            expect(find.text('对话正文字号'), findsOneWidget);
            expect(find.text('代码块与差异字号'), findsOneWidget);
            expect(find.text('主题色'), findsOneWidget);
            expect(tester.takeException(), isNull);

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(milliseconds: 50));
            container.dispose();
          }
        }
      },
    );

    test('Built-in Liquid Glass parameters remain locked to exact iOS 27 optical baseline', () {
      const defaults = AndroidGlassTuning.defaults;
      expect(defaults.profile, AndroidGlassProfile.ios27);
      expect(defaults.classicTinted, isFalse);
      expect(defaults.tint, 0.5);
      expect(defaults.diffusion, 0.5);
      expect(defaults.highlights, 0.5);
      expect(GrassBagGlassConfig.defaultOpticalStrength, 0.50);

      for (final brightness in [Brightness.light, Brightness.dark]) {
        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
        final chrome = KyantLiquidGlassStyle.chrome(
          tokens,
          GrassBagGlassTier.liquid,
          opticalStrength: GrassBagGlassConfig.defaultOpticalStrength,
        );
        expect(chrome.tuned(defaults), same(chrome));
        final surface = GrassBagGlassConfig.surfaceSettings(
          tokens,
          GrassBagGlassTier.liquid,
          opticalStrength: GrassBagGlassConfig.defaultOpticalStrength,
        );
        expect(surface.lensModel, GlassLensModel.paraxial);
        expect(surface.refractiveIndex, closeTo(1.26, 0.02));
      }
    });

    test('Legacy storage and config imports with custom/ios26 tuning auto-normalize cleanly', () async {
      final legacyPrefs = <String, dynamic>{
        'isDark': true,
        'accent': 'moss',
        'glassTier': 'custom_legacy_value',
        'glassOpticalStrength': 0.96,
        'androidGlassTuning': {
          'profile': 'ios26',
          'classicTinted': true,
          'tint': 0.88,
          'diffusion': 0.12,
          'highlights': 0.91,
        },
      };

      SharedPreferences.setMockInitialValues({
        'grassbag.prefs.v2': jsonEncode(legacyPrefs),
      });
      GrassBagStorage.instance.resetCacheForTest();
      GrassBagController.preloadedInitialPrefs = legacyPrefs;
      addTearDown(() => GrassBagController.preloadedInitialPrefs = null);

      final container = ProviderContainer();
      addTearDown(container.dispose);

      // Cold-start normalization
      final initialState = container.read(appProvider);
      expect(initialState.isDark, isTrue);
      expect(initialState.accent, GrassBagAccent.moss);
      expect(initialState.glassTier, GrassBagGlassTier.liquid);
      expect(initialState.glassOpticalStrength, GrassBagGlassConfig.defaultOpticalStrength);
      expect(initialState.androidGlassTuning, AndroidGlassTuning.defaults);

      // Async hydration normalization
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final hydrated = container.read(appProvider);
      expect(hydrated.glassOpticalStrength, GrassBagGlassConfig.defaultOpticalStrength);
      expect(hydrated.androidGlassTuning, AndroidGlassTuning.defaults);

      // Legacy config JSON import normalization
      final ctrl = container.read(appProvider.notifier);
      final legacyImport = jsonEncode({
        'schema': 'grassbag-app-config-v3',
        'prefs': {
          'isDark': false,
          'accent': 'amber',
          'glassTier': 'liquid',
          'glassOpticalStrength': 0.05,
          'androidGlassTuning': {
            'profile': 'ios26',
            'classicTinted': true,
            'tint': 0.0,
            'diffusion': 1.0,
            'highlights': 0.0,
          },
        },
      });
      expect(ctrl.importConfigJson(legacyImport), isTrue);
      final afterImport = container.read(appProvider);
      expect(afterImport.isDark, isFalse);
      expect(afterImport.accent, GrassBagAccent.amber);
      expect(afterImport.glassTier, GrassBagGlassTier.liquid);
      expect(afterImport.glassOpticalStrength, GrassBagGlassConfig.defaultOpticalStrength);
      expect(afterImport.androidGlassTuning, AndroidGlassTuning.defaults);
    });

    testWidgets(
      'Phone Settings home aligns pill-less bold "设置" title directly beside back button on one row with >=44px hit target',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
        tester.view.viewPadding = const FakeViewPadding(top: 47, bottom: 34);
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapAppearanceTestApp(
            SettingsPage(onOpenWebUi: () {}),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        // No 2-row large scroll title above search bar.
        expect(find.byType(GrassBagLargeScrollTitle), findsNothing);

        final header = find.byType(GrassBagUnifiedHeader);
        expect(header, findsOneWidget);
        final backBtn = find.descendant(
          of: header,
          matching: find.byType(GrassBagGlassCircleButton),
        );
        final title = find.descendant(of: header, matching: find.text('设置'));
        expect(backBtn, findsOneWidget);
        expect(title, findsOneWidget);

        // Title must NOT be wrapped in a centered GrassBagGlass capsule.
        expect(
          find.ancestor(of: title, matching: find.byType(GrassBagGlass)),
          findsNothing,
        );

        final backRect = tester.getRect(backBtn);
        final titleRect = tester.getRect(title);

        // Back button respects top safe area and preserves >= 44x44 touch target.
        expect(backRect.top, greaterThanOrEqualTo(47.0));
        expect(backRect.width, greaterThanOrEqualTo(44.0));
        expect(backRect.height, greaterThanOrEqualTo(44.0));

        // "设置" sits right beside the back button (left-aligned, ~13px gap) on the exact same midline.
        expect(titleRect.left - backRect.right, inInclusiveRange(10.0, 18.0));
        expect((backRect.center.dy - titleRect.center.dy).abs(), lessThan(1.5));

        // Verify scrolling down activates smooth scroll veil with zero exceptions.
        await tester.drag(find.byType(ListView).first, const Offset(0, -180));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  });
}
