import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _buildTestApp(
  Widget child, {
  Brightness brightness = Brightness.dark,
  GrassBagAccent accent = GrassBagAccent.teal,
  ProviderContainer? container,
}) {
  final app = MaterialApp(
    theme: GrassBagTokens.resolve(accent, brightness).toMaterialTheme(),
    builder: (context, inner) =>
        GlassAccessibilityScope(child: inner ?? const SizedBox.shrink()),
    home: Scaffold(body: Center(child: child)),
  );
  if (container != null) {
    return UncontrolledProviderScope(container: container, child: app);
  }
  return ProviderScope(child: app);
}

void main() {
  group('Kyant0 Optical Engine & Apple WWDC25 Liquid Glass Alignment Suite', () {
    testWidgets(
      'GrassBagGlass aligns lower shape with upper shadow across Liquid, Frosted, and Capsule geometries and mounts GlassGlow inside GlassContainer',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        // 1. Liquid tier superellipse card (`borderRadius: 24`):
        //    Lower shape MUST be `LiquidRoundedSuperellipse(24)` and `GlassGlow` MUST sit INSIDE `GlassContainer`
        await tester.pumpWidget(
          _buildTestApp(
            const GrassBagGlass(
              key: ValueKey('liquid-card'),
              tier: GrassBagGlassTier.liquid,
              borderRadius: 24,
              interactiveGlow: true,
              child: SizedBox(width: 180, height: 64),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final liquidContainerFinder = find.descendant(
          of: find.byKey(const ValueKey('liquid-card')),
          matching: find.byType(GlassContainer),
        );
        expect(liquidContainerFinder, findsOneWidget);
        final liquidContainer = tester.widget<GlassContainer>(liquidContainerFinder);
        expect(liquidContainer.shape, isA<LiquidRoundedSuperellipse>());
        expect(liquidContainer.quality, GlassQuality.premium);
        // GlassGlow must be a descendant OF GlassContainer (never an ancestor!)
        expect(
          find.descendant(of: liquidContainerFinder, matching: find.byType(GlassGlow)),
          findsOneWidget,
        );

        // 2. Frosted tier card (`GlassQuality.standard` uses circular-arc ClipRRect internally):
        //    Lower shape MUST be `LiquidRoundedRectangle(24)` to match ClipRRect 0.00px!
        await tester.pumpWidget(
          _buildTestApp(
            const GrassBagGlass(
              key: ValueKey('frosted-card'),
              tier: GrassBagGlassTier.frosted,
              borderRadius: 24,
              child: SizedBox(width: 180, height: 64),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final frostedContainer = tester.widget<GlassContainer>(
          find.descendant(
            of: find.byKey(const ValueKey('frosted-card')),
            matching: find.byType(GlassContainer),
          ),
        );
        expect(frostedContainer.quality, GlassQuality.standard);
        expect(frostedContainer.shape, isA<LiquidRoundedRectangle>());

        // 3. Capsule pill (`borderRadius: 999`) in Liquid tier:
        //    Lower shape MUST use true circular semicircle ends (`LiquidRoundedRectangle(999)`),
        //    never pointed superellipse-999 ends, and compact bevel thickness must be clamped!
        await tester.pumpWidget(
          _buildTestApp(
            const GrassBagGlass(
              key: ValueKey('capsule-pill'),
              tier: GrassBagGlassTier.liquid,
              borderRadius: 999,
              height: 40,
              child: SizedBox(width: 140, height: 40),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final capsuleContainer = tester.widget<GlassContainer>(
          find.descendant(
            of: find.byKey(const ValueKey('capsule-pill')),
            matching: find.byType(GlassContainer),
          ),
        );
        expect(capsuleContainer.shape, isA<LiquidRoundedRectangle>());
        expect(capsuleContainer.settings!.thickness, lessThanOrEqualTo(18.0));
      },
    );

    testWidgets(
      'GrassBagGlassSlider maintains identical 44.0pt height across Liquid, Frosted, and Solid tiers and mounts zero Opacity SaveLayer when disabled',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = false;
        addTearDown(() => GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null);
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;
        addTearDown(() => GrassBagGlassConfig.webOpticalEngineOverrideForTesting = null);
        try {
          final heights = <GrassBagGlassTier, double>{};
          for (final tier in GrassBagGlassTier.values) {
            await tester.pumpWidget(
              _buildTestApp(
                SizedBox(
                  width: 240,
                  child: GrassBagGlassSlider(
                    key: ValueKey('slider-${tier.name}'),
                    value: 0.5,
                    min: 0.0,
                    max: 1.0,
                    tier: tier,
                    onChanged: (_) {},
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            heights[tier] =
                tester.getSize(find.byKey(ValueKey('slider-${tier.name}'))).height;
          }
          expect(heights[GrassBagGlassTier.liquid], closeTo(44.0, 0.01));
          expect(heights[GrassBagGlassTier.frosted], closeTo(44.0, 0.01));
          expect(heights[GrassBagGlassTier.solid], closeTo(44.0, 0.01));

          // Disabled Liquid slider & switch must NOT wrap live BackdropFilter controls in `Opacity`!
          await tester.pumpWidget(
            _buildTestApp(
              Column(
                mainAxisSize: MainAxisSize.min,
                children: const [
                  SizedBox(
                    width: 240,
                    child: GrassBagGlassSlider(
                      key: ValueKey('disabled-liquid-slider'),
                      value: 0.4,
                      min: 0.0,
                      max: 1.0,
                      tier: GrassBagGlassTier.liquid,
                      onChanged: null,
                    ),
                  ),
                  GrassBagGlassSwitch(
                    key: ValueKey('disabled-liquid-switch'),
                    value: true,
                    tier: GrassBagGlassTier.liquid,
                    onChanged: null,
                  ),
                ],
              ),
            ),
          );
          await tester.pumpAndSettle();

          final glassSliderFinder = find.descendant(
            of: find.byKey(const ValueKey('disabled-liquid-slider')),
            matching: find.byType(GlassSlider),
          );
          expect(glassSliderFinder, findsOneWidget);
          expect(
            find.ancestor(
              of: glassSliderFinder,
              matching: find.descendant(
                of: find.byKey(const ValueKey('disabled-liquid-slider')),
                matching: find.byType(Opacity),
              ),
            ),
            findsNothing,
          );
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'GrassBagGlassCircleButton and GrassBagGlassPillButton disable competing swell & drag stretch while GrassBagGlassLongPressTrigger is active',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        await tester.pumpWidget(
          _buildTestApp(
            GrassBagGlassLongPressTrigger(
              key: const ValueKey('lp-circle-trigger'),
              isCircle: true,
              tier: GrassBagGlassTier.liquid,
              menuBuilder: (_) => GrassBagLongPressMenuSpec(
                items: [
                  GrassBagContextMenuItem(
                    icon: CupertinoIcons.sparkles,
                    label: '测试菜单项',
                    onTap: () {},
                  ),
                ],
              ),
              child: GrassBagGlassCircleButton(
                key: const ValueKey('lp-circle-btn'),
                icon: CupertinoIcons.ellipsis,
                tier: GrassBagGlassTier.liquid,
                onTap: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // At rest: normal interactive stretch & scale are enabled.
        GlassButton restingBtn = tester.widget<GlassButton>(
          find.descendant(
            of: find.byKey(const ValueKey('lp-circle-btn')),
            matching: find.byType(GlassButton),
          ),
        );
        expect(restingBtn.interactionScale, closeTo(1.04, 0.001));
        expect(restingBtn.stretch, greaterThan(0.0));

        // Hold down past the long-press menu threshold: trigger opens context menu and locks
        // `interactionScale: 1.0, stretch: 0.0` so scrubbing the menu NEVER warps the button!
        final center = tester.getCenter(find.byKey(const ValueKey('lp-circle-btn')));
        final gesture = await tester.startGesture(center);
        await tester.pump(const Duration(milliseconds: 520));

        expect(find.text('测试菜单项'), findsOneWidget);
        GlassButton activeBtn = tester.widget<GlassButton>(
          find.descendant(
            of: find.byKey(const ValueKey('lp-circle-btn')),
            matching: find.byType(GlassButton),
          ),
        );
        expect(activeBtn.interactionScale, equals(1.0));
        expect(activeBtn.stretch, equals(0.0));

        await gesture.up();
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'Scrolled showGrassBagSheet mounts zero ShaderMask above Liquid Glass switches and sliders (Impeller subpass origin safety)',
      (tester) async {
        late BuildContext hostContext;
        await tester.pumpWidget(
          _buildTestApp(
            Builder(
              builder: (ctx) {
                hostContext = ctx;
                return const SizedBox(width: 100, height: 40);
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        showGrassBagSheet<void>(
          hostContext,
          title: '光学对齐测试弹窗',
          bodyBuilder: (_) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (int i = 0; i < 14; i++)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('设置项 $i'),
                      GrassBagGlassSwitch(
                        key: ValueKey('sheet-switch-$i'),
                        value: i.isEven,
                        tier: GrassBagGlassTier.liquid,
                        onChanged: (_) {},
                      ),
                    ],
                  ),
                ),
            ],
          ),
        );
        await tester.pumpAndSettle();

        // Scroll the sheet body down so `_topFadeNotifier.value > 0`
        await tester.drag(find.byType(SingleChildScrollView).first, const Offset(0, -140));
        await tester.pumpAndSettle();

        // Verify ZERO ShaderMask exists anywhere above the sheet body controls!
        expect(
          find.ancestor(
            of: find.byKey(const ValueKey('sheet-switch-4')),
            matching: find.byType(ShaderMask),
          ),
          findsNothing,
        );
      },
    );

    testWidgets(
      'Frosted GrassBagSegmentedControl with >= 6 items uses clipped scrollable capsule and KyantLiquidGlass uses ClipRSuperellipse on rounded cards',
      (tester) async {
        await tester.pumpWidget(
          _buildTestApp(
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 300,
                  child: GrassBagSegmentedControl(
                    key: const ValueKey('frosted-6-seg'),
                    tier: GrassBagGlassTier.frosted,
                    labels: const ['全部', '文件', '终端', '运行', '工作区', '统计'],
                    selectedIndex: 0,
                    onSelected: (_) {},
                  ),
                ),
                KyantLiquidGlass(
                  key: const ValueKey('kyant-superellipse-card'),
                  borderRadius: BorderRadius.circular(22),
                  clipBehavior: Clip.antiAlias,
                  style: KyantLiquidGlassStyle.prismShowcase(
                    GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark),
                    GrassBagGlassTier.liquid,
                    blurRadius: 1.5,
                  ),
                  child: const SizedBox(width: 180, height: 56),
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 6-tab Frosted segmented control must NOT mount unclipped GlassSegmentedControl
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('frosted-6-seg')),
            matching: find.byType(GlassSegmentedControl),
          ),
          findsNothing,
        );
        expect(find.text('统计'), findsOneWidget);

        // KyantLiquidGlass rounded card must clip with continuous Apple ClipRSuperellipse!
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('kyant-superellipse-card')),
            matching: find.byType(ClipRSuperellipse),
          ),
          findsWidgets,
        );
      },
    );

    testWidgets(
      'Native Apple iOS 26/27 optical calibration eliminates 360-degree ambientRim ring, unifies 135-degree directional light across Light & Dark, zeroes Frosted double-rimLight, and keeps GlassContainer unclipped for uNativeEdge',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        const expectedLightAngle = 0.75 * math.pi;
        for (final accent in GrassBagAccent.values) {
          for (final brightness in Brightness.values) {
            final t = GrassBagTokens.resolve(accent, brightness);
            for (final tier in const [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
              final clear = GrassBagGlassConfig.surfaceSettings(t, tier, elevated: false);
              final elev = GrassBagGlassConfig.surfaceSettings(t, tier, elevated: true);
              final navBar = GrassBagGlassConfig.navBarSettings(t, tier);
              final sheet = GrassBagGlassConfig.sheetSettings(t, tier);
              final dialog = GrassBagGlassConfig.sheetSettings(t, tier, isDialog: true);
              final prism = GrassBagGlassConfig.prismLensSettings(t, tier);

              for (final s in [clear, elev, navBar, sheet, dialog, prism]) {
                // Zero 360° white plastic wireframe ring (`uEdgeConfig.x` step(0.001) guard)
                expect(s.ambientRim, equals(0.0));
                // Unified 135° upper-left directional specular lighting in both Light & Dark
                expect(s.lightAngle, closeTo(expectedLightAngle, 1e-4));
                if (tier == GrassBagGlassTier.frosted) {
                  // Standard quality must keep rimLight == 0 so AdaptiveGlass._withoutNativeMaterial
                  // never double-injects 0.5 * rimLight on top of ambientStrength!
                  expect(s.rimLight, equals(0.0));
                } else {
                  // Native iOS 27 half-point outer/inner specular bubble edge
                  expect(s.rimShade, greaterThanOrEqualTo(0.45));
                }
              }
              if (tier == GrassBagGlassTier.liquid) {
                expect(sheet.frostOpacity, greaterThanOrEqualTo(0.92));
                expect(dialog.frostOpacity, closeTo(1.0, 1e-4));
              }
            }
          }
        }

        // Verify GrassBagGlass keeps GlassContainer clipBehavior == Clip.none so uNativeEdge's
        // outer 1-physical-px specular rim is never shaved off or double-antialiased!
        await tester.pumpWidget(
          _buildTestApp(
            const GrassBagGlass(
              key: ValueKey('unclipped-native-edge-card'),
              tier: GrassBagGlassTier.liquid,
              borderRadius: 24,
              elevated: true,
              child: SizedBox(width: 180, height: 64),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final container = tester.widget<GlassContainer>(
          find.descendant(
            of: find.byKey(const ValueKey('unclipped-native-edge-card')),
            matching: find.byType(GlassContainer),
          ),
        );
        expect(container.clipBehavior, equals(Clip.none));
      },
    );

    testWidgets(
      'TurnView user message with leading markdown quote renders ClipRSuperellipse + inner left border cleanly without Border.paint non-uniform assertion',
      (tester) async {
        final turn = NormalizedTurn(
          turnId: 'turn-quote-regression',
          stableKey: 'turn-quote-regression',
          status: 'completed',
          userMessage: const NormalizedUserMessage(
            id: 'u-quote-1',
            text: '> 引用上一段回复的关键结论\n> 第二行引用\n\n请基于这段引用继续优化液态玻璃细节。',
          ),
          assistantText: '好的，已按原生液态玻璃规范统一曲率与光影。',
        );

        await tester.pumpWidget(
          _buildTestApp(
            SingleChildScrollView(
              child: TurnView(
                turn: turn,
                onOpenTerminal: () {},
              ),
            ),
            brightness: Brightness.light,
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.textContaining('引用上一段回复的关键结论'), findsOneWidget);
        expect(find.textContaining('请基于这段引用继续优化液态玻璃细节'), findsOneWidget);
      },
    );

    testWidgets(
      'GrassBagUnifiedHeader(revealTitleOnScroll: true) reveals genuine GrassBagGlass title capsule when scrolled and GrassBagEmptyStateCard renders dual glass actions',
      (tester) async {
        final scrollProgress = ValueNotifier<double>(0.0);
        addTearDown(scrollProgress.dispose);

        await tester.pumpWidget(
          _buildTestApp(
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GrassBagUnifiedHeader(
                  key: const ValueKey('reveal-header'),
                  title: '设置',
                  tier: GrassBagGlassTier.liquid,
                  revealTitleOnScroll: true,
                  scrollProgressListenable: scrollProgress,
                  onBack: () {},
                ),
                GrassBagEmptyStateCard(
                  key: const ValueKey('dual-empty-card'),
                  icon: CupertinoIcons.sparkles,
                  title: '暂无运行任务',
                  subtitle: '点击下方按钮创建或刷新状态',
                  actionLabel: '新建任务',
                  actionIcon: CupertinoIcons.add,
                  primaryAction: true,
                  onAction: () {},
                  secondaryActionLabel: '刷新',
                  secondaryActionIcon: CupertinoIcons.refresh,
                  onSecondaryAction: () {},
                  tier: GrassBagGlassTier.liquid,
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();

        scrollProgress.value = 1.0;
        await tester.pumpAndSettle();

        expect(
          find.descendant(
            of: find.byKey(const ValueKey('reveal-header')),
            matching: find.byType(GrassBagGlass),
          ),
          findsWidgets,
        );
        expect(find.text('设置'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('dual-empty-card')),
            matching: find.byType(GrassBagPrimaryGlassButton),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('dual-empty-card')),
            matching: find.byType(GrassBagSecondaryGlassButton),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'Image Lightbox renders full-viewport non-zero backdrops across all 4 studio surfaces, syncs HUD Liquid Glass brightness in Light Mode app, and allows vertical pan when zoomed in',
      (tester) async {
        debugResetRememberedImagePreviewSurface();
        addTearDown(debugResetRememberedImagePreviewSurface);

        final png1x1 = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==',
        );
        late BuildContext hostCtx;
        await tester.pumpWidget(
          _buildTestApp(
            Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return const SizedBox(width: 80, height: 40);
              },
            ),
            // Light-mode app theme: previously caused white-on-white HUD buttons & 0x0 backdrop!
            brightness: Brightness.light,
          ),
        );
        await tester.pumpAndSettle();

        final viewSize = tester.view.physicalSize / tester.view.devicePixelRatio;
        showImagePreviewDialog(
          hostCtx,
          bytes: png1x1,
          title: 'transparent-diagram.png',
          mimeType: 'image/png',
        );
        await tester.pumpAndSettle();

        // 1. Default Dark surface must cover 100% of the viewport (never 0x0!) and switch HUD theme to Dark!
        final darkBackdropFinder = find.byKey(const ValueKey('lb-surf-dark'));
        expect(darkBackdropFinder, findsOneWidget);
        expect(tester.getSize(darkBackdropFinder), equals(viewSize));
        final closeOnDarkCtx = tester.element(find.byIcon(CupertinoIcons.xmark));
        expect(Theme.of(closeOnDarkCtx).brightness, equals(Brightness.dark));
        if (GrassBagGlassConfig.useKyantLiquidEngine) {
          // Both HUD clusters sit above a contrast gradient. Keep the
          // underlying photo visible instead of applying the chat material.
          final close = closeOnDarkCtx.findAncestorWidgetOfExactType<KyantLiquidGlass>();
          expect(close?.style.regularSamples, 0);
          final selector = tester.element(find.byKey(const ValueKey('lightbox-surf-opt-light')));
          final lens = selector.findAncestorWidgetOfExactType<KyantLiquidGlass>();
          expect(lens?.style.regularSamples, 0);
        }

        // 2. Direct 1-tap switch to Light (`浅色`) & LightGrid (`亮格`) & DarkGrid (`暗格`) surfaces:
        await tester.tap(find.byKey(const ValueKey('lightbox-surf-opt-light')));
        await tester.pumpAndSettle();
        final lightBackdropFinder = find.byKey(const ValueKey('lb-surf-light'));
        expect(lightBackdropFinder, findsOneWidget);
        expect(tester.getSize(lightBackdropFinder), equals(viewSize));
        expect(
          Theme.of(tester.element(find.byIcon(CupertinoIcons.xmark))).brightness,
          equals(Brightness.light),
        );

        await tester.tap(find.byKey(const ValueKey('lightbox-surf-opt-lightGrid')));
        await tester.pumpAndSettle();
        expect(tester.getSize(find.byKey(const ValueKey('lb-surf-light-grid'))), equals(viewSize));

        await tester.tap(find.byKey(const ValueKey('lightbox-surf-opt-darkGrid')));
        await tester.pumpAndSettle();
        expect(tester.getSize(find.byKey(const ValueKey('lb-surf-dark-grid'))), equals(viewSize));
        expect(
          Theme.of(tester.element(find.byIcon(CupertinoIcons.xmark))).brightness,
          equals(Brightness.dark),
        );

        // 3. Double-tap to zoom in (2.5x), then drag vertically: outer dismiss gesture must NOT
        //    steal the vertical drag or dismiss the dialog!
        final ivFinder = find.byType(InteractiveViewer);
        expect(ivFinder, findsOneWidget);
        final center = tester.getCenter(ivFinder);
        await tester.tapAt(center);
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tapAt(center);
        await tester.pumpAndSettle();

        final ivWidget = tester.widget<InteractiveViewer>(ivFinder);
        final zoomedScale = ivWidget.transformationController!.value.getMaxScaleOnAxis();
        expect(zoomedScale, greaterThan(2.0));
        final tyBeforePan = ivWidget.transformationController!.value.getTranslation().y;

        await tester.drag(ivFinder, const Offset(0, -140));
        await tester.pumpAndSettle();

        // Lightbox remains open and InteractiveViewer vertically translated the zoomed image!
        expect(find.text('transparent-diagram.png'), findsOneWidget);
        final tyAfterPan = ivWidget.transformationController!.value.getTranslation().y;
        expect((tyAfterPan - tyBeforePan).abs(), greaterThan(10.0));

        await tester.tap(find.byIcon(CupertinoIcons.xmark));
        await tester.pumpAndSettle();
      },
    );

    test(
      'deleteSessionsBatch purges deleted sessions from offline_history_v1, startup_snapshot_v1, pendingOutbox, and saved hostContexts',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final storage = GrassBagStorage.instance;
        await storage.saveOfflineHistory({
          'local': {
            'savedAt': 1000,
            'sessions': {
              'pending-session-del': {
                'id': 'pending-session-del',
                'title': 'To Be Deleted',
                'turns': [
                  {'turnId': 't1', 'userText': 'secret', 'assistantText': 'reply'},
                ],
              },
              'sess-keep': {
                'id': 'sess-keep',
                'title': 'Keep Me',
                'turns': [
                  {'turnId': 't2', 'userText': 'keep', 'assistantText': 'kept'},
                ],
              },
            },
          },
        });
        await storage.saveStartupSnapshot({
          'local': {
            'v': 2,
            'origin': '',
            'updatedAtMs': 1000,
            'activeWorkspace': '',
            'sessions': [
              {'id': 'pending-session-del', 'title': 'To Be Deleted'},
              {'id': 'sess-keep', 'title': 'Keep Me'},
            ],
            'workspaces': const [],
          },
        });
        await storage.savePendingOutbox([
          {
            'id': 'out-del',
            'hostId': 'local',
            'sessionId': 'pending-session-del',
            'text': 'unsent secret',
          },
          {
            'id': 'out-keep',
            'hostId': 'local',
            'sessionId': 'sess-keep',
            'text': 'unsent keep',
          },
        ]);
        await storage.saveHostContexts({
          'local': {
            'lastSessionId': 'pending-session-del',
            'sessionDrafts': {
              'pending-session-del': 'draft to delete',
              'sess-keep': 'draft to keep',
            },
          },
        });

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        // Wait for async storage hydration (`_loadPersistedState`) to finish.
        await Future<void>.delayed(const Duration(milliseconds: 120));

        await ctrl.deleteSessionsBatch({'pending-session-del'});
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final offlineAfter = await storage.loadOfflineHistory();
        final offlineSessions =
            (offlineAfter['local'] as Map?)?['sessions'] as Map? ?? const {};
        expect(offlineSessions.containsKey('pending-session-del'), isFalse);
        expect(offlineSessions.containsKey('sess-keep'), isTrue);

        final snapAfter = await storage.loadStartupSnapshot();
        final snapSessions =
            ((snapAfter['local'] as Map?)?['sessions'] as List?) ?? const [];
        expect(
          snapSessions.any((s) => s is Map && s['id'] == 'pending-session-del'),
          isFalse,
        );
        expect(
          snapSessions.any((s) => s is Map && s['id'] == 'sess-keep'),
          isTrue,
        );

        final outboxAfter = await storage.loadPendingOutbox();
        expect(outboxAfter.any((e) => e['sessionId'] == 'pending-session-del'), isFalse);
        expect(outboxAfter.any((e) => e['sessionId'] == 'sess-keep'), isTrue);

        final hostCtxAfter = await storage.loadHostContexts();
        expect(hostCtxAfter['local']?['lastSessionId'], isNot('pending-session-del'));
        final draftsAfter = (hostCtxAfter['local']?['sessionDrafts'] as Map?) ?? const {};
        expect(draftsAfter.containsKey('pending-session-del'), isFalse);
        expect(draftsAfter['sess-keep'], equals('draft to keep'));
      },
    );

    testWidgets(
      'GrassBagSmoothDisclosure keeps TextField FocusNode focused across full spring expand settlement',
      (tester) async {
        final focusNode = FocusNode();
        final textCtrl = TextEditingController();
        addTearDown(() {
          focusNode.dispose();
          textCtrl.dispose();
        });
        var expanded = false;

        await tester.pumpWidget(
          StatefulBuilder(
            builder: (ctx, setLocal) => _buildTestApp(
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ElevatedButton(
                    onPressed: () {
                      setLocal(() => expanded = !expanded);
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (expanded) focusNode.requestFocus();
                      });
                    },
                    child: const Text('Toggle Search'),
                  ),
                  GrassBagSmoothDisclosure(
                    expanded: expanded,
                    child: SizedBox(
                      width: 240,
                      child: GrassBagTextField(
                        controller: textCtrl,
                        focusNode: focusNode,
                        placeholder: 'Search...',
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        await tester.tap(find.text('Toggle Search'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(focusNode.hasFocus, isTrue);

        // Settle completely past the 230ms spring duration (where `fullyExpandedAtRest` becomes true):
        // focus MUST remain attached without unmounting the child TextField!
        await tester.pumpAndSettle();
        expect(focusNode.hasFocus, isTrue);
        await tester.enterText(find.byType(EditableText), 'liquid glass');
        expect(textCtrl.text, 'liquid glass');
      },
    );

    testWidgets(
      'SessionsDrawer overflow button exposes quickActions (置顶 / 重命名 / 归档) alongside menu items',
      (tester) async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        GrassBagStorage.instance.resetCacheForTest();
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(
          sessions: const [
            ChatSessionItem(id: 'sess-menu-1', title: '测试会话菜单', group: '今天'),
          ],
          activeSessionId: 'sess-menu-1',
        );

        await tester.pumpWidget(
          _buildTestApp(
            SizedBox(
              width: 340,
              height: 680,
              child: SessionsSidebar(
                isTabletDocked: false,
                onOpenTerminal: () {},
                onOpenFeatures: () {},
                onOpenSettings: () {},
                onOpenHostsSettings: () {},
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        final moreBtn = find.byIcon(CupertinoIcons.ellipsis);
        expect(moreBtn, findsWidgets);
        await tester.tap(moreBtn.last);
        await tester.pumpAndSettle();

        expect(find.text('置顶'), findsOneWidget);
        expect(find.text('重命名'), findsOneWidget);
        expect(find.text('归档'), findsOneWidget);
        expect(find.text('删除对话'), findsOneWidget);
      },
    );
  });
}
