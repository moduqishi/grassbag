import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/android_glass_tuning.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const defaults = AndroidGlassTuning.defaults;
  const tier = GrassBagGlassTier.liquid;
  final light = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);

  test('partial, invalid and old preferences cannot poison the shader', () {
    expect(defaults.merge(null), defaults);
    expect(defaults.merge('broken'), defaults);
    final tuning = defaults.merge({
      'profile': 'ios26',
      'classicTinted': true,
      'tint': 0.374,
      'diffusion': -1,
      'highlights': 4,
    });
    expect(tuning.tint, 0.37);
    expect(tuning.effectiveTint, 1);
    expect(tuning.diffusion, 0);
    expect(tuning.highlights, 1);
    expect(defaults.merge(tuning.toJson()), tuning);
    expect(tuning.merge({'profile': 'other', 'highlights': double.nan}), tuning);
    expect(tuning.copyWith(profile: AndroidGlassProfile.ios27).effectiveTint, 0.37);
  });

  test('two profiles keep Clear, tint, thermal budgets and panel passes distinct', () {
    final regular = KyantLiquidGlassStyle.chrome(light, tier, elevated: true);
    final classic = defaults.copyWith(profile: AndroidGlassProfile.ios26);
    expect(regular.tuned(defaults), same(regular));
    expect(regular.tuned(classic).regularFieldRadius(18), lessThan(regular.regularFieldRadius(18)));
    expect(regular.tuned(classic).ambientEdgeDarken, lessThan(regular.ambientEdgeDarken));
    expect(regular.tuned(classic).highlightAlpha, lessThan(regular.highlightAlpha));
    final clear = KyantLiquidGlassStyle.chrome(light, tier, clear: true);
    final action = KyantLiquidGlassStyle.button(light, tier, tint: Colors.blue);
    final nested = KyantLiquidGlassStyle.nestedControl(light, tier);
    final sheet = KyantLiquidGlassStyle.sheet(light, tier);
    final lowPower = KyantLiquidGlassStyle.chrome(light, tier, reduceDispersion: true);
    final lifted =
        KyantLiquidGlassStyle.liftedLens(light, pressProgress: 1, reduceDispersion: true);
    for (final end in [0.0, 1.0]) {
      final tuning = defaults.copyWith(diffusion: end, tint: end);
      for (final style in [clear, action, nested, lifted]) {
        expect(style.tuned(tuning), style);
      }
      expect(regular.tuned(tuning).blurRadius, lessThan(3.2));
      expect(sheet.tuned(tuning).blurRadius, greaterThan(3.2));
      expect(sheet.tuned(tuning).regularSamples, 0);
      expect(lowPower.tuned(tuning).regularSamples, 8);
      expect(lifted.tuned(tuning).chromaticAberration, lessThanOrEqualTo(0.38));
    }
    final matte = defaults.copyWith(highlights: 0);
    for (final style in [regular, clear, action, sheet, lifted]) {
      expect(style.tuned(matte).highlightAlpha, 0);
      expect(style.tuned(matte).specularSheen, 0);
      expect(style.tuned(matte).refractionAmount, style.refractionAmount);
    }
    expect(regular.tuned(defaults.copyWith(tint: 1)).regularFieldRadius(18),
        regular.regularFieldRadius(18));
    expect(regular.tuned(defaults.copyWith(diffusion: 1)).surfaceColor, regular.surfaceColor);
  });

  test('default preserves local detail; only explicit extra diffusion uses a wide field', () {
    final normal = KyantLiquidGlassStyle.chrome(light, tier);
    final economy = KyantLiquidGlassStyle.chrome(light, tier, reduceDispersion: true);
    for (final material in [normal, economy]) {
      expect(material.regularBodyReads, 5);
      expect(material.fallbackBlurRadius, 0);
      final crisp = material.tuned(defaults.copyWith(diffusion: 0));
      expect(crisp.regularBodyReads, 1);
      expect(crisp.refractionAmount, material.refractionAmount);
      expect(crisp.highlightAlpha, material.highlightAlpha);
      final soft = material.tuned(defaults.copyWith(diffusion: 1));
      expect(soft.regularBodyReads, 1 + material.regularSamples);
      expect(soft.fallbackBlurRadius, greaterThan(0));
    }
    for (final media in [
      KyantLiquidGlassStyle.chrome(light, tier, clear: true),
      KyantLiquidGlassStyle.button(light, tier, clear: true),
    ]) {
      expect(media.regularBodyReads, 0);
      expect(media.blurRadius, 0);
      expect(media.refractionAmount, greaterThan(0));
    }
  });

  testWidgets('interaction tickers stop after settling and on a mid-fling motion override',
      (tester) async {
    final controller = KyantDampedDragController(
      vsync: tester,
      initialValue: 0,
      minValue: 0,
      maxValue: 1,
    );
    addTearDown(controller.dispose);
    int pulses = 0;
    controller.addListener(() => pulses++);
    final baseline = tester.binding.transientCallbackCount;
    controller.press();
    controller.updateValue(0.42);
    controller.settleTo(1, normalizedVelocity: 1.4);
    await tester.pumpAndSettle(const Duration(milliseconds: 16));
    expect(controller.progress, closeTo(1, 0.001));
    expect(controller.pressProgress, closeTo(0, 0.001));
    expect(tester.binding.transientCallbackCount, baseline);
    final settled = pulses;
    expect(settled, greaterThan(0));
    await tester.pump(const Duration(seconds: 10));
    expect(pulses, settled);

    controller.animateToValue(0.3);
    controller.updateValue(0.5);
    await tester.pump(const Duration(milliseconds: 16));
    controller.animateToValue(0.7, reduceMotion: true);
    expect(controller.value, 0.7);
    expect(controller.scaleX, 1);
    expect(controller.scaleY, 1);
    expect(controller.pressProgress, 0);
    expect(tester.binding.transientCallbackCount, baseline);
    final snapped = pulses;
    await tester.pump(const Duration(seconds: 10));
    expect(pulses, snapped);
    expect(tester.binding.transientCallbackCount, baseline);
  });

  testWidgets('fallback does not blur a standard control or remount content when changing strength',
      (tester) async {
    final child = GlobalKey();
    final style = KyantLiquidGlassStyle.chrome(light, tier);
    Widget scene(double diffusion) => AndroidGlassTuningScope(
          value: defaults.copyWith(diffusion: diffusion),
          child: MaterialApp(
            theme: light.toMaterialTheme(),
            home: Center(
                child: KyantLiquidGlass(
              style: style,
              isCapsule: true,
              child: SizedBox(key: child, width: 160, height: 48),
            )),
          ),
        );
    await tester.pumpWidget(scene(0.5));
    await tester.pumpAndSettle();
    final before = child.currentContext;
    expect(before, isNotNull);
    if (!KyantLiquidGlassEngine.isSupported) {
      expect(tester.widget<BackdropFilter>(find.byType(BackdropFilter)).enabled, isFalse);
      await tester.pumpWidget(scene(1));
      expect(tester.widget<BackdropFilter>(find.byType(BackdropFilter)).enabled, isTrue);
      await tester.pumpWidget(scene(0));
      expect(tester.widget<BackdropFilter>(find.byType(BackdropFilter)).enabled, isFalse);
      expect(child.currentContext, same(before));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('app navigator, settings gestures, semantic steps, persistence and reset',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.preloadedInitialPrefs = null;
    addTearDown(() => GrassBagController.preloadedInitialPrefs = null);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final controller = container.read(appProvider.notifier);
    controller.setGlassTier(tier);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const GrassBagApp(skipLaunchGate: true),
    ));
    await tester.pumpAndSettle();
    final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
    unawaited(nav.push<void>(MaterialPageRoute(
      builder: (_) => SettingsPage(initialSection: SettingsSection.appearance, onOpenWebUi: () {}),
    )));
    await tester.pumpAndSettle();

    Finder key(String name) => find.byKey(ValueKey('glass-$name'));
    Future<void> tap(String name, double fraction) async {
      final target = key(name);
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      final rect = tester.getRect(target);
      await tester.tapAt(Offset(rect.left + rect.width * fraction, rect.center.dy));
      await tester.pumpAndSettle();
    }

    AndroidGlassTuning getTuning() => container.read(appProvider).androidGlassTuning;
    expect(find.byType(AndroidGlassTuningScope), findsOneWidget);
    expect(key('tint-slider'), findsOneWidget);
    await tap('tint-slider', 0.74);
    final continuous = getTuning().tint;
    expect(continuous, greaterThan(0.65));
    await tap('reference-profile', 0.25);
    expect(getTuning().profile, AndroidGlassProfile.ios26);
    expect(key('tint-slider'), findsNothing);
    expect(getTuning().effectiveTint, 0);
    await tap('classic-tint', 0.75);
    expect(getTuning().effectiveTint, 1);
    await tap('reference-profile', 0.75);
    expect(getTuning().effectiveTint, continuous);
    await tap('diffusion-slider', 0.2);
    expect(getTuning().diffusion, lessThan(0.25));
    final slider = find.descendant(
      of: key('highlights-slider'),
      matching: find.byWidgetPredicate((w) => w is Semantics && w.properties.slider == true),
    );
    tester.widget<Semantics>(slider).properties.onIncrease!();
    await tester.pumpAndSettle();
    final saved = getTuning();
    expect(saved.highlights, 0.55);
    expect(
        tester.widget<AndroidGlassTuningScope>(find.byType(AndroidGlassTuningScope)).value, saved);
    final prefs = await tester.runAsync(() => GrassBagStorage.instance.loadPrefs());
    expect(prefs?['androidGlassTuning'], saved.toJson());
    GrassBagController.preloadedInitialPrefs = prefs;
    final restarted = ProviderContainer();
    addTearDown(restarted.dispose);
    expect(restarted.read(appProvider).androidGlassTuning, saved);

    final backup = controller.exportConfigJson();
    await tap('tuning-reset', 0.5);
    expect(getTuning(), defaults);
    expect(controller.importConfigJson(backup), isTrue);
    await tester.pumpAndSettle();
    expect(getTuning(), saved);
    controller.setGlassTier(GrassBagGlassTier.solid);
    await tester.pumpAndSettle();
    expect(key('reference-profile'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
