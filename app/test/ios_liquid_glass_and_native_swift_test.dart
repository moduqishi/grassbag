import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:grassbag/ui_adapter/flutter_impeller_backend.dart';
import 'package:grassbag/ui_adapter/surface_host.dart';

Widget _wrapIos({
  required Widget child,
  bool isDark = false,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    isDark ? Brightness.dark : Brightness.light,
  );
  return GrassBagGlassTierScope(
    tier: tier,
    child: MaterialApp(
      theme: tokens.toMaterialTheme(),
      home: Scaffold(body: Center(child: child)),
    ),
  );
}

void main() {
  tearDown(() {
    GrassBagAppleNativeUi.enabled.value = true;
    GrassBagGlassConfig.supportsNativeShaderBackdropOverrideForTesting = null;
  });

  testWidgets(
    'GrassBagGlassSwitch/Slider/SegmentedControl hot-switch when GrassBagAppleNativeUi.enabled toggles on iOS',
    variant: const TargetPlatformVariant(<TargetPlatform>{TargetPlatform.iOS}),
    (tester) async {
      GrassBagAppleNativeUi.enabled.value = true;

      await tester.pumpWidget(
        _wrapIos(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GrassBagGlassSwitch(
                value: true,
                tier: GrassBagGlassTier.liquid,
                onChanged: (_) {},
              ),
              GrassBagGlassSlider(
                value: 0.5,
                min: 0.0,
                max: 1.0,
                tier: GrassBagGlassTier.liquid,
                onChanged: (_) {},
              ),
              GrassBagSegmentedControl(
                labels: const ['液态', '磨砂', '纯色'],
                selectedIndex: 0,
                tier: GrassBagGlassTier.liquid,
                onSelected: (_) {},
              ),
            ],
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(GbAppleHigSwitch), findsOneWidget);
      expect(find.byType(GbAppleHigSlider), findsOneWidget);
      expect(find.byType(GbAppleHigSegmentedControl), findsOneWidget);

      // Hot-toggle Apple Native UI OFF without rebuilding parent widget.
      GrassBagAppleNativeUi.enabled.value = false;
      await tester.pump();

      expect(find.byType(GbAppleHigSwitch), findsNothing);
      expect(find.byType(GbAppleHigSlider), findsNothing);
      expect(find.byType(GbAppleHigSegmentedControl), findsNothing);

      // Hot-toggle Apple Native UI back ON.
      GrassBagAppleNativeUi.enabled.value = true;
      await tester.pump();

      expect(find.byType(GbAppleHigSwitch), findsOneWidget);
      expect(find.byType(GbAppleHigSlider), findsOneWidget);
      expect(find.byType(GbAppleHigSegmentedControl), findsOneWidget);
    },
  );

  testWidgets(
    'Appearance settings page rebuilds Apple Native UI toggle immediately on tap',
    variant: const TargetPlatformVariant(<TargetPlatform>{TargetPlatform.iOS}),
    (tester) async {
      GrassBagAppleNativeUi.enabled.value = true;

      final container = ProviderContainer();
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: _wrapIos(
            child: SettingsPage(
              initialSection: SettingsSection.appearance,
              onOpenWebUi: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(container.read(appProvider).useAppleNativeUi, isTrue);

      // Scroll down to reveal the "使用 Apple 原生组件" toggle.
      final scrollable = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.text('使用 Apple 原生组件'),
        300,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();

      final toggleRow = find.ancestor(
        of: find.text('使用 Apple 原生组件'),
        matching: find.byType(GrassBagListTile),
      );
      final switchFinder = find.descendant(
        of: toggleRow,
        matching: find.byType(GrassBagGlassSwitch),
      );
      expect(switchFinder, findsOneWidget);
      expect(tester.widget<GrassBagGlassSwitch>(switchFinder).value, isTrue);

      // Toggle OFF via controller (simulating user tap) and verify widget updates immediately.
      container.read(appProvider.notifier).setUseAppleNativeUi(false);
      await tester.pump();

      expect(container.read(appProvider).useAppleNativeUi, isFalse);
      expect(GrassBagAppleNativeUi.enabled.value, isFalse);
      expect(tester.widget<GrassBagGlassSwitch>(switchFinder).value, isFalse);

      // Toggle back ON and verify widget updates immediately.
      container.read(appProvider.notifier).setUseAppleNativeUi(true);
      await tester.pump();

      expect(container.read(appProvider).useAppleNativeUi, isTrue);
      expect(GrassBagAppleNativeUi.enabled.value, isTrue);
      expect(tester.widget<GrassBagGlassSwitch>(switchFinder).value, isTrue);

      // Drain _persistPrefs() 180ms debounce timer.
      await tester.pump(const Duration(milliseconds: 250));
    },
  );

  test('supportsNativeShaderBackdrop respects test override', () {
    GrassBagGlassConfig.supportsNativeShaderBackdropOverrideForTesting = true;
    expect(GrassBagGlassConfig.supportsNativeShaderBackdrop, isTrue);
    GrassBagGlassConfig.supportsNativeShaderBackdropOverrideForTesting = false;
    expect(GrassBagGlassConfig.supportsNativeShaderBackdrop, isFalse);
  });

  testWidgets(
      'GbPageRoot exposes null backend when Apple Native UI is disabled',
      variant: const TargetPlatformVariant(<TargetPlatform>{TargetPlatform.iOS}),
      (tester) async {
    GrassBagAppleNativeUi.enabled.value = false;
    GbPageBackend? observed;

    await tester.pumpWidget(
      MaterialApp(
        home: GbPageRoot(
          child: Builder(
            builder: (context) {
              observed = GbPageScope.of(context);
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 3));

    expect(observed, isNull);
  });
}
