import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

double _contrastRatio(Color fg, Color bg) {
  final l1 = fg.computeLuminance();
  final l2 = bg.computeLuminance();
  final hi = math.max(l1, l2);
  final lo = math.min(l1, l2);
  return (hi + 0.05) / (lo + 0.05);
}

Widget _wrapTestApp(
  Widget child, {
  Brightness brightness = Brightness.light,
  GrassBagAccent accent = GrassBagAccent.teal,
  bool disableAnimations = false,
  ProviderContainer? container,
}) {
  final app = MaterialApp(
    theme: GrassBagTokens.resolve(accent, brightness).toMaterialTheme(),
    builder: (context, inner) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: disableAnimations),
      child: GlassAccessibilityScope(child: inner ?? const SizedBox.shrink()),
    ),
    home: Scaffold(body: child),
  );
  if (container != null) {
    return UncontrolledProviderScope(container: container, child: app);
  }
  return ProviderScope(child: app);
}

void main() {
  group('Apple HIG iOS 26/27 Liquid Glass, Anti-Ghosting & Motion Overhaul', () {
    test('All 12 Light & Dark themes pass WCAG AA contrast for primary, primaryHi, onPrimary & text tokens', () {
      for (final accent in GrassBagAccent.values) {
        for (final brightness in Brightness.values) {
          final t = GrassBagTokens.resolve(accent, brightness);
          final label = '${accent.name}/${brightness.name}';

          // Primary text & secondary text over solid card and base canvas
          expect(
            _contrastRatio(t.text, t.cardSolid),
            greaterThanOrEqualTo(7.0),
            reason: '$label text on cardSolid must meet AAA',
          );
          expect(
            _contrastRatio(t.text2, t.cardSolid),
            greaterThanOrEqualTo(4.5),
            reason: '$label text2 on cardSolid must meet AA',
          );
          expect(
            _contrastRatio(t.text3, t.cardSolid),
            greaterThanOrEqualTo(4.5),
            reason: '$label text3 on cardSolid must meet AA',
          );
          // onPrimary over primary button fill
          expect(
            _contrastRatio(t.onPrimary, t.primary),
            greaterThanOrEqualTo(4.5),
            reason: '$label onPrimary on primary must meet AA',
          );
          // primary over primarySoft blended onto cardSolid
          final softOnCard = Color.alphaBlend(t.primarySoft, t.cardSolid);
          expect(
            _contrastRatio(t.primary, softOnCard),
            greaterThanOrEqualTo(4.5),
            reason: '$label primary on primarySoft/cardSolid must meet AA',
          );
          // primaryHi readable over bgSolid
          expect(
            _contrastRatio(t.primaryHi, t.bgSolid),
            greaterThanOrEqualTo(4.5),
            reason: '$label primaryHi on bgSolid must meet AA',
          );
        }
      }
    });

    test('Zero-ghosting paraxial Liquid Glass hierarchy: Clear < Regular Elevated < Sheet < Dialog', () {
      for (final brightness in Brightness.values) {
        final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
        final clearSurf = GrassBagGlassConfig.surfaceSettings(
          t,
          GrassBagGlassTier.liquid,
          elevated: false,
        );
        final navBar = GrassBagGlassConfig.navBarSettings(t, GrassBagGlassTier.liquid);
        final regElev = GrassBagGlassConfig.surfaceSettings(
          t,
          GrassBagGlassTier.liquid,
          elevated: true,
        );
        final sheet = GrassBagGlassConfig.sheetSettings(t, GrassBagGlassTier.liquid);
        final dialog = GrassBagGlassConfig.sheetSettings(
          t,
          GrassBagGlassTier.liquid,
          isDialog: true,
        );

        // Every readable preset uses paraxial lens & calibrated lighting:
        // Light mode uses clean single rimLight (zero quadruple-rim wash), while Dark mode
        // adds subtle calibrated specular & Fresnel so obsidian glass catches light naturally.
        for (final cfg in [clearSurf, navBar, regElev, sheet, dialog]) {
          expect(cfg.lensModel, GlassLensModel.paraxial);
          if (t.isDark) {
            expect(cfg.lightIntensity, inInclusiveRange(0.10, 0.22));
            expect(cfg.fresnelStrength, inInclusiveRange(0.20, 0.36));
            expect(cfg.ambientStrength, inInclusiveRange(0.02, 0.08));
          } else {
            expect(cfg.lightIntensity, 0.0);
            expect(cfg.fresnelStrength, 0.0);
            expect(cfg.ambientStrength, 0.0);
          }
        }
        // Clear floating chrome revives subtle paraxial CA (frost == 0), while frosted sheets stay zero-CA.
        expect(clearSurf.chromaticAberration, inInclusiveRange(0.01, 0.03));
        expect(navBar.chromaticAberration, inInclusiveRange(0.01, 0.03));
        expect(regElev.chromaticAberration, 0.0);
        expect(sheet.chromaticAberration, 0.0);
        expect(dialog.chromaticAberration, 0.0);

        // Strict Apple HIG visual hierarchy: airy clear (.clear) < regular chrome < sheet < dialog (.regular single-pass frost)
        expect(clearSurf.frost, 0.0);
        expect(navBar.frost, 0.0);
        expect(regElev.frost, greaterThanOrEqualTo(12.0));
        expect(regElev.blur, lessThanOrEqualTo(0.8));
        expect(sheet.frost, greaterThanOrEqualTo(regElev.frost));
        expect(sheet.blur, lessThanOrEqualTo(0.8));
        expect(dialog.frost, greaterThanOrEqualTo(sheet.frost));
        expect(regElev.glassColor.a, greaterThan(clearSurf.glassColor.a));
        expect(sheet.glassColor.a, greaterThan(regElev.glassColor.a));
        expect(dialog.glassColor.a, greaterThanOrEqualTo(sheet.glassColor.a));

        // Light nav bar gates whitening so dark text stays crisp instead of milky
        if (!t.isDark) {
          expect(navBar.whitenGated, isTrue);
          expect(navBar.glassColor.a, lessThanOrEqualTo(0.35));
        } else {
          // Dark mode glass uses deep obsidian tint (low luminance), never milky white wash!
          expect(navBar.glassColor.computeLuminance(), lessThan(0.08));
          expect(sheet.glassColor.computeLuminance(), lessThan(0.08));
        }
      }
    });

    testWidgets('GrassBagPrimaryGlassButton & SecondaryGlassButton auto-render solid capsules inside refractive glass', (tester) async {
      await tester.pumpWidget(
        _wrapTestApp(
          InheritedLiquidGlass(
            settings: const LiquidGlassSettings(),
            avoidsRefraction: true,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GrassBagPrimaryGlassButton(
                  label: '保存',
                  tier: GrassBagGlassTier.liquid,
                  onTap: () {},
                ),
                GrassBagSecondaryGlassButton(
                  label: '取消',
                  tier: GrassBagGlassTier.liquid,
                  onTap: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final buttons = tester.widgetList<GlassButton>(find.byType(GlassButton)).toList();
      expect(buttons, hasLength(2));
      for (final btn in buttons) {
        expect(btn.surfaceStyle, GlassSurfaceStyle.solid);
        expect(btn.useOwnLayer, isFalse);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('GrassBagSmoothDisclosure relaxes ClipRect when fully expanded and supports useMaterialize', (tester) async {
      bool expanded = true;
      late StateSetter setOuterState;
      await tester.pumpWidget(
        _wrapTestApp(
          StatefulBuilder(
            builder: (_, setState) {
              setOuterState = setState;
              return GrassBagSmoothDisclosure(
                expanded: expanded,
                fade: false,
                useMaterialize: true,
                materializeTier: GrassBagGlassTier.solid,
                child: const SizedBox(key: ValueKey('disc-child'), height: 40, width: 120),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('disc-child')), findsOneWidget);
      // Fully expanded at rest -> skips ClipRect so outer shadows are never sheared!
      expect(
        find.descendant(
          of: find.byType(GrassBagSmoothDisclosure),
          matching: find.byType(ClipRect),
        ),
        findsNothing,
      );

      setOuterState(() => expanded = false);
      await tester.pump(const Duration(milliseconds: 50));
      // Mid-collapse -> ClipRect wraps SizeTransition cleanly
      expect(
        find.descendant(
          of: find.byType(GrassBagSmoothDisclosure),
          matching: find.byType(ClipRect),
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('disc-child')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('GrassBagUnifiedHeader prevents title overlap with 3 trailing action buttons on narrow phones', (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        _wrapTestApp(
          Align(
            alignment: Alignment.topCenter,
            child: GrassBagUnifiedHeader(
              title: '插件与扩展中心',
              tier: GrassBagGlassTier.solid,
              onBack: () {},
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GrassBagGlassCircleButton(
                    icon: CupertinoIcons.search,
                    tooltip: '搜索',
                    tier: GrassBagGlassTier.solid,
                    useOwnLayer: false,
                    onTap: () {},
                  ),
                  const SizedBox(width: 6),
                  GrassBagGlassCircleButton(
                    icon: CupertinoIcons.add,
                    tooltip: '新增',
                    tier: GrassBagGlassTier.solid,
                    useOwnLayer: false,
                    onTap: () {},
                  ),
                  const SizedBox(width: 6),
                  GrassBagGlassCircleButton(
                    icon: CupertinoIcons.refresh,
                    tooltip: '刷新',
                    tier: GrassBagGlassTier.solid,
                    useOwnLayer: false,
                    onTap: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final titleRect = tester.getRect(find.text('插件与扩展中心'));
      final searchRect = tester.getRect(find.byIcon(CupertinoIcons.search));
      expect(titleRect.right, lessThanOrEqualTo(searchRect.left));
      expect(tester.takeException(), isNull);
    });

    testWidgets('GrassBagScrollEdgeMist dynamically responds to scrollProgressListenable', (tester) async {
      final progress = ValueNotifier<double>(0.0);
      addTearDown(progress.dispose);

      await tester.pumpWidget(
        _wrapTestApp(
          GrassBagScrollEdgeMist(
            tier: GrassBagGlassTier.liquid,
            topPad: 24.0,
            scrollProgressListenable: progress,
          ),
        ),
      );
      await tester.pump();

      double topAlpha() {
        final box = tester.widget<DecoratedBox>(
          find.descendant(
            of: find.byType(GrassBagScrollEdgeMist),
            matching: find.byType(DecoratedBox),
          ),
        );
        final grad = (box.decoration as BoxDecoration).gradient! as LinearGradient;
        return grad.colors.first.a;
      }

      final restAlpha = topAlpha();
      progress.value = 1.0;
      await tester.pump();
      final scrolledAlpha = topAlpha();

      expect(restAlpha, lessThan(0.45));
      expect(scrolledAlpha, greaterThan(restAlpha + 0.20));
      expect(scrolledAlpha, inInclusiveRange(0.58, 0.78));
      expect(tester.takeException(), isNull);
    });

    testWidgets('Solid spring segmented control & switch animate smoothly without exceptions', (tester) async {
      var segIdx = 0;
      var switchVal = false;
      await tester.pumpWidget(
        _wrapTestApp(
          StatefulBuilder(
            builder: (_, setState) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 300,
                  child: GrassBagSegmentedControl(
                    labels: const ['已安装', '插件市场', '动态模块'],
                    selectedIndex: segIdx,
                    tier: GrassBagGlassTier.solid,
                    onSelected: (i) => setState(() => segIdx = i),
                  ),
                ),
                const SizedBox(height: 16),
                GrassBagGlassSwitch(
                  value: switchVal,
                  tier: GrassBagGlassTier.solid,
                  onChanged: (v) => setState(() => switchVal = v),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('插件市场'));
      await tester.pumpAndSettle();
      expect(segIdx, 1);

      await tester.tap(find.byType(GrassBagGlassSwitch));
      await tester.pumpAndSettle();
      expect(switchVal, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('showGrassBagSheet gesture-coupled scrim disposes cleanly across rapid open/close', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      late BuildContext hostCtx;

      await tester.pumpWidget(
        _wrapTestApp(
          container: container,
          Builder(
            builder: (ctx) {
              hostCtx = ctx;
              return const Center(child: Text('Host'));
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      showGrassBagSheet<void>(
        hostCtx,
        title: '手势联动测试',
        subtitle: '向下拖拽联动淡出蒙层',
        bodyBuilder: (_) => const SizedBox(height: 160, child: Center(child: Text('Sheet Body'))),
      );
      await tester.pumpAndSettle();
      expect(find.text('Sheet Body'), findsOneWidget);

      // Dismiss and step through the full reverse transition — must NEVER throw disposed ValueNotifier!
      Navigator.of(hostCtx).pop();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      expect(find.text('Sheet Body'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('GrassBagToastOverlay keeps ONE persistent glass pill when replacing toasts', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _wrapTestApp(
          container: container,
          const Stack(
            children: [
              Center(child: Text('Main')),
              GrassBagToastOverlay(bottomOffset: 24, isGlobalHost: true),
            ],
          ),
        ),
      );
      await tester.pump();

      final ctrl = container.read(appProvider.notifier);
      ctrl.showToast('第一条提示', tone: ToastTone.info);
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.text('第一条提示'), findsOneWidget);
      expect(find.byType(GrassBagGlass), findsOneWidget);

      // Replace toast mid-flight -> STILL exactly ONE GrassBagGlass pill (zero double-glass ghosting!)
      ctrl.showToast('第二条提示', tone: ToastTone.ok);
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byType(GrassBagGlass), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.text('第二条提示'), findsOneWidget);
      expect(find.byType(GrassBagGlass), findsOneWidget);

      ctrl.dismissToast();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
