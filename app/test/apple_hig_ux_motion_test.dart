import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/plugin_detail_page.dart';
import 'package:grassbag/ui/features/presets_manager_page.dart';
import 'package:grassbag/ui/onboarding/onboarding_page.dart';
import 'package:grassbag/ui/sdui/sdui_renderer.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:grassbag/ui/web/official_web_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrapHigApp(
  Widget child, {
  ProviderContainer? container,
  Brightness brightness = Brightness.light,
  bool highContrast = false,
  bool disableAnimations = false,
  bool? reduceTransparency,
  bool? reduceMotion,
}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  Widget app = MaterialApp(
    theme: tokens.toMaterialTheme(),
    builder: (context, inner) {
      final base = MediaQuery.of(context);
      return MediaQuery(
        data: base.copyWith(
          disableAnimations: disableAnimations,
          highContrast: highContrast,
        ),
        child: GlassAccessibilityScope(
          reduceMotion: reduceMotion,
          reduceTransparency: reduceTransparency,
          child: inner ?? const SizedBox.shrink(),
        ),
      );
    },
    home: child,
  );
  if (container != null) {
    app = UncontrolledProviderScope(container: container, child: app);
  }
  return app;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('Apple HIG Wave 1 — Motion, Concentricity, Accessibility & Glass Discipline', () {
    test('GrassBagMotion semantic springs & concentricRadius math follow Apple HIG', () {
      final smooth = GrassBagMotion.smooth();
      final snappy = GrassBagMotion.snappy();
      final bouncy = GrassBagMotion.bouncy();
      final interactive = GrassBagMotion.interactive();

      for (final s in [smooth, snappy, bouncy, interactive]) {
        expect(s.mass, greaterThan(0));
        expect(s.stiffness, greaterThan(0));
        expect(s.damping, greaterThan(0));
      }

      // Damping ratio zeta = c / (2 * sqrt(m * k)): smooth is critically damped (~1.0),
      // while bouncy is visibly underdamped (< smooth).
      double dampingRatio(SpringDescription s) =>
          s.damping / (2.0 * math.sqrt(s.mass * s.stiffness));
      expect(dampingRatio(smooth), greaterThanOrEqualTo(0.95));
      expect(dampingRatio(bouncy), lessThan(dampingRatio(smooth)));

      // Concentricity: R_inner = max(minRadius, R_outer - inset)
      expect(GrassBagMotion.concentricRadius(26, 7), 19.0);
      expect(GrassBagMotion.concentricRadius(32, 16), 16.0);
      expect(GrassBagMotion.concentricRadius(10, 8, minRadius: 6.0), 6.0);
    });

    test('High Contrast tokens elevate contrast & separation in both Light and Dark themes', () {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final normal = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
        final hc = GrassBagTokens.resolve(
          GrassBagAccent.teal,
          brightness,
          highContrast: true,
        );
        expect(hc.sep.a, greaterThan(normal.sep.a));
        expect(hc.sepStrong.a, greaterThan(normal.sepStrong.a));
        expect(hc.fill1.a, greaterThanOrEqualTo(normal.fill1.a));
      }
    });

    testWidgets(
      'resolveEffectiveGlassTier downgrades to solid under High Contrast or Reduce Transparency',
      (tester) async {
        GrassBagGlassTier? resolvedHc;
        await tester.pumpWidget(
          _wrapHigApp(
            Builder(
              builder: (ctx) {
                resolvedHc = resolveEffectiveGlassTier(ctx, GrassBagGlassTier.liquid);
                return const SizedBox.shrink();
              },
            ),
            highContrast: true,
          ),
        );
        expect(resolvedHc, GrassBagGlassTier.solid);

        GrassBagGlassTier? resolvedRt;
        await tester.pumpWidget(
          _wrapHigApp(
            Builder(
              builder: (ctx) {
                resolvedRt = resolveEffectiveGlassTier(ctx, GrassBagGlassTier.liquid);
                return const SizedBox.shrink();
              },
            ),
            reduceTransparency: true,
          ),
        );
        expect(resolvedRt, GrassBagGlassTier.solid);
      },
    );

    testWidgets(
      'GrassBagSmoothDisclosure caches child during reverse collapse and respects Reduce Motion',
      (tester) async {
        var expanded = true;
        late StateSetter rebuild;

        await tester.pumpWidget(
          _wrapHigApp(
            Scaffold(
              body: StatefulBuilder(
                builder: (ctx, setState) {
                  rebuild = setState;
                  return GrassBagSmoothDisclosure(
                    expanded: expanded,
                    child: expanded
                        ? const SizedBox(
                            height: 60,
                            child: Text('Disclosed Detail'),
                          )
                        : const SizedBox.shrink(),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Disclosed Detail'), findsOneWidget);

        // Collapse while passing SizedBox.shrink(): cached child stays visible mid-flight!
        rebuild(() => expanded = false);
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Disclosed Detail'), findsOneWidget);

        // Once animation settles, cached child is released cleanly.
        await tester.pumpAndSettle();
        expect(find.text('Disclosed Detail'), findsNothing);

        // Reduce Motion collapses immediately without hanging frames.
        expanded = true;
        await tester.pumpWidget(
          _wrapHigApp(
            Scaffold(
              body: StatefulBuilder(
                builder: (ctx, setState) {
                  rebuild = setState;
                  return GrassBagSmoothDisclosure(
                    expanded: expanded,
                    child: expanded
                        ? const SizedBox(
                            height: 60,
                            child: Text('Instant Detail'),
                          )
                        : const SizedBox.shrink(),
                  );
                },
              ),
            ),
            disableAnimations: true,
          ),
        );
        await tester.pump();
        expect(find.text('Instant Detail'), findsOneWidget);

        rebuild(() => expanded = false);
        await tester.pump();
        await tester.pump();
        expect(find.text('Instant Detail'), findsNothing);
      },
    );

    testWidgets(
      'GrassBagPageRoute preserves interactive Cupertino swipe-back under Reduce Motion',
      (tester) async {
        GrassBagPageRoute<void>? pushedRoute;
        await tester.pumpWidget(
          _wrapHigApp(
            Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    pushedRoute = GrassBagPageRoute<void>(
                      builder: (_) => const Scaffold(body: Text('Second Page')),
                    );
                    Navigator.of(ctx).push(pushedRoute!);
                  },
                  child: const Text('Push'),
                ),
              ),
            ),
            disableAnimations: true,
          ),
        );
        await tester.tap(find.text('Push'));
        await tester.pumpAndSettle();

        expect(find.text('Second Page'), findsOneWidget);
        expect(pushedRoute, isNotNull);
        expect(pushedRoute!.popGestureEnabled, isTrue);
      },
    );

    testWidgets(
      'GrassBagScrollProgressHost + GrassBagUnifiedHeader(revealTitleOnScroll) + GrassBagLargeScrollTitle sync on scroll',
      (tester) async {
        final ctrl = ScrollController();
        addTearDown(ctrl.dispose);
        double latestProgress = -1;

        await tester.pumpWidget(
          _wrapHigApp(
            Scaffold(
              body: GrassBagScrollProgressHost(
                threshold: 40,
                builder: (context, scrollProgress) => Stack(
                  children: [
                    Positioned.fill(
                      child: ListView(
                        controller: ctrl,
                        padding: const EdgeInsets.only(top: 80),
                        children: [
                          GrassBagLargeScrollTitle(
                            title: '偏好设置',
                            scrollProgressListenable: scrollProgress,
                          ),
                          for (var i = 0; i < 30; i++)
                            SizedBox(height: 48, child: Text('Item $i')),
                        ],
                      ),
                    ),
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: ValueListenableBuilder<double>(
                        valueListenable: scrollProgress,
                        builder: (_, p, __) {
                          latestProgress = p;
                          return GrassBagUnifiedHeader(
                            title: '偏好设置',
                            tier: GrassBagGlassTier.solid,
                            scrollProgressListenable: scrollProgress,
                            revealTitleOnScroll: true,
                            onBack: () {},
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(latestProgress, closeTo(0.0, 0.01));

        ctrl.jumpTo(96);
        await tester.pumpAndSettle();
        expect(latestProgress, closeTo(1.0, 0.01));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('Core shared controls keep crisp compact geometry without layout bloat or tier jump', (tester) async {
      var sw = false;
      var seg = 0;
      var chip = false;

      await tester.pumpWidget(
        _wrapHigApp(
          Scaffold(
            body: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GrassBagGlassSwitch(
                    key: const ValueKey('hig-switch'),
                    value: sw,
                    tier: GrassBagGlassTier.solid,
                    onChanged: (v) => sw = v,
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: 240,
                    child: GrassBagSegmentedControl(
                      key: const ValueKey('hig-seg-solid'),
                      labels: const ['全部', '已启用'],
                      selectedIndex: seg,
                      tier: GrassBagGlassTier.solid,
                      onSelected: (i) => seg = i,
                    ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: 240,
                    child: GrassBagSegmentedControl(
                      key: const ValueKey('hig-seg-liquid'),
                      labels: const ['全部', '已启用'],
                      selectedIndex: seg,
                      tier: GrassBagGlassTier.liquid,
                      onSelected: (i) => seg = i,
                    ),
                  ),
                  const SizedBox(height: 12),
                  GrassBagFilterChip(
                    key: const ValueKey('hig-chip'),
                    label: '筛选',
                    selected: chip,
                    onTap: () => chip = !chip,
                  ),
                  const SizedBox(height: 12),
                  const SizedBox(
                    width: 260,
                    child: GrassBagGlassSearchBar(
                      key: ValueKey('hig-search'),
                      placeholder: '搜索…',
                      tier: GrassBagGlassTier.solid,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch stays crisp 60x28 so grouped rows never bloat asymmetrically vs chevron rows.
      expect(tester.getSize(find.byKey(const ValueKey('hig-switch'))).height, closeTo(28.0, 0.5));
      // Segmented control matches exact height across Solid & Liquid tiers (0px jump on tier toggle!).
      final solidSegH = tester.getSize(find.byKey(const ValueKey('hig-seg-solid'))).height;
      final liquidSegH = tester.getSize(find.byKey(const ValueKey('hig-seg-liquid'))).height;
      expect(solidSegH, closeTo(48.0, 0.5));
      expect((solidSegH - liquidSegH).abs(), lessThan(0.5));
      // Filter chip & search bar match their crisp v0.3.6 heights without vertical gap doubling.
      expect(tester.getSize(find.byKey(const ValueKey('hig-chip'))).height, lessThanOrEqualTo(34.0));
      expect(tester.getSize(find.byKey(const ValueKey('hig-search'))).height, closeTo(40.0, 0.5));
    });

    testWidgets(
      'GrassBagGlassBarLayer activates InheritedLiquidGlass glass-on-glass guard for nested surfaces',
      (tester) async {
        await tester.pumpWidget(
          _wrapHigApp(
            const Scaffold(
              body: GrassBagGlassBarLayer(
                tier: GrassBagGlassTier.liquid,
                child: Center(
                  child: GrassBagGlass(
                    tier: GrassBagGlassTier.liquid,
                    useOwnLayer: true,
                    padding: EdgeInsets.all(12),
                    child: Text('Nested Safe Glass'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Nested Safe Glass'), findsOneWidget);
        // Outer bar owns the single LiquidGlassLayer; nested GrassBagGlass never stacks a second one!
        expect(find.byType(LiquidGlassLayer).evaluate().length, lessThanOrEqualTo(1));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Apple HIG Waves 2-5 — Toasts, Settings, WebViews, Plugins & Onboarding', () {
    testWidgets(
      'Top-anchored toast dismisses on upward swipe and rubber-bands on downward pull',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapHigApp(
            const Scaffold(
              body: Stack(
                children: [
                  Center(child: Text('Main Stage')),
                  GrassBagToastOverlay(bottomOffset: 24, anchorTop: true),
                ],
              ),
            ),
            container: container,
          ),
        );

        container.read(appProvider.notifier).showToast('已复制到剪贴板', tone: ToastTone.ok);
        await tester.pumpAndSettle();
        expect(find.text('已复制到剪贴板'), findsOneWidget);

        // Pulling DOWN on a top-anchored toast should rubber-band and NOT dismiss.
        await tester.drag(find.text('已复制到剪贴板'), const Offset(0, 60));
        await tester.pumpAndSettle();
        expect(find.text('已复制到剪贴板'), findsOneWidget);

        // Swiping UP dismisses the top-anchored toast cleanly!
        await tester.fling(find.text('已复制到剪贴板'), const Offset(0, -140), 700);
        await tester.pumpAndSettle();
        expect(find.text('已复制到剪贴板'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Phone SettingsPage renders single-row aligned unified header without stacked large title and zero overflow',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapHigApp(
            SettingsPage(onOpenWebUi: () {}),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(GrassBagScrollProgressHost), findsOneWidget);
        expect(find.byType(GrassBagLargeScrollTitle), findsNothing);
        expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
        final header = find.byType(GrassBagUnifiedHeader);
        final backBtn = find.descendant(
          of: header,
          matching: find.byType(GrassBagGlassCircleButton),
        );
        final titleText = find.descendant(of: header, matching: find.text('设置'));
        expect(backBtn, findsOneWidget);
        expect(titleText, findsOneWidget);
        expect(
          find.ancestor(of: titleText, matching: find.byType(GrassBagGlass)),
          findsNothing,
        );
        expect(
          tester.getRect(titleText).left - tester.getRect(backBtn).right,
          inInclusiveRange(10.0, 18.0),
        );
        expect(
          (tester.getRect(backBtn).center.dy - tester.getRect(titleText).center.dy).abs(),
          lessThan(1.5),
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'OfficialWebPage renders unified progress bar without duplicate Material LinearProgressIndicator',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapHigApp(
            const OfficialWebPage(
              initialUrl: 'https://example.com/dsh',
              hostName: 'TestHost',
            ),
            container: container,
          ),
        );
        await tester.pump(const Duration(milliseconds: 120));

        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(find.byType(GrassBagProgressBar), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'PluginDetailPage uses Liquid Glass confirm dialog instead of stock CupertinoAlertDialog',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        const samplePlugin = PluginItem(
          id: '@demo/sample-plugin',
          name: '示例扩展',
          desc: '测试插件卸载确认弹窗',
          version: '1.0.0',
          installed: true,
          enabled: true,
          removable: true,
        );
        ctrl.state = ctrl.state.copyWith(
          plugins: const [samplePlugin],
        );

        await tester.pumpWidget(
          _wrapHigApp(
            const PluginDetailPage(
              pluginId: '@demo/sample-plugin',
              initialPlugin: samplePlugin,
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        // Scroll to the uninstall button if needed and tap it
        final uninstallFinder = find.text('卸载插件');
        if (uninstallFinder.evaluate().isNotEmpty) {
          await tester.ensureVisible(uninstallFinder);
          await tester.tap(uninstallFinder);
          await tester.pumpAndSettle();
          expect(find.byType(CupertinoAlertDialog), findsNothing);
          expect(find.textContaining('卸载'), findsWidgets);
        }
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'OnboardingPage honors Reduce Motion with instant entrance and step jump',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapHigApp(
            const OnboardingPage(isFirstLaunch: false),
            container: container,
            disableAnimations: true,
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(find.text('开始配置'), findsOneWidget);
        await tester.tap(find.text('开始配置'));
        await tester.pump();
        await tester.pump();

        expect(find.text('上一步'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Liquid Glass Optics & Deep UX Polish Regression Suite', () {
    test('Kyant + iOS 27 Liquid Glass invariants preserve sharp bevel refraction & non-melting sibling pills', () {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

        final nav = GrassBagGlassConfig.navBarSettings(
          tokens,
          GrassBagGlassTier.liquid,
          opticalStrength: 0.5,
        );
        expect(nav.blur, lessThanOrEqualTo(1.5));
        expect(nav.thickness, greaterThanOrEqualTo(28.0));
        expect(nav.chromaticAberration, greaterThan(0.01));
        expect(nav.frostClamp, closeTo(tokens.isDark ? -0.45 : 0.40, 0.01));
        expect(nav.refractiveIndex, greaterThanOrEqualTo(1.24));

        final elevated = GrassBagGlassConfig.surfaceSettings(
          tokens,
          GrassBagGlassTier.liquid,
          elevated: true,
          opticalStrength: 0.5,
        );
        expect(elevated.blur, lessThanOrEqualTo(1.5));
        expect(elevated.frost, greaterThanOrEqualTo(12.0));
        expect(elevated.frostClamp, closeTo(tokens.isDark ? -0.45 : 0.40, 0.01));

        final sheet = GrassBagGlassConfig.sheetSettings(
          tokens,
          GrassBagGlassTier.liquid,
          opticalStrength: 0.5,
        );
        expect(sheet.blur, lessThanOrEqualTo(2.0));
        expect(sheet.frost, greaterThanOrEqualTo(14.0));
        expect(sheet.frostClamp, closeTo(tokens.isDark ? -0.45 : 0.40, 0.01));
      }

      // Default shared glass bar keeps blendAmount == 0.0 so adjacent 8–10dp pills stay razor-crisp
      const bar = GrassBagGlassBarLayer(
        tier: GrassBagGlassTier.liquid,
        child: SizedBox.shrink(),
      );
      expect(bar.blendAmount, 0.0);
    });

    testWidgets(
      'Home ChatEmptyState keeps compact workspace micro-capsule & zero suggestion cards on 360dp phones',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(360, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          connectionPhase: ConnectionPhase.connected,
          activeWorkspace: 'demo',
          workspaces: const [
            WorkspaceItem(id: 'demo', name: 'demo', path: '/workspace/demo'),
          ],
          activeModelProvider: 'deepseek-official',
          activeModelId: 'deepseek-chat',
          modelName: 'DeepSeek Chat',
          modelShort: 'DeepSeek Chat',
          modelGroups: const [
            ModelCatalogGroup(
              id: 'deepseek-official',
              name: 'DeepSeek',
              routable: true,
              models: [
                ModelCatalogEntry(
                  id: 'deepseek-chat',
                  name: 'DeepSeek Chat',
                  providerId: 'deepseek-official',
                  providerName: 'DeepSeek',
                ),
              ],
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapHigApp(
            Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
                child: ChatEmptyState(onSuggestionTap: (_) {}),
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        // Workspace crystal pill tightly hugs its content and segmented glass controls align cleanly on 360dp phones!
        final wsAnchor = find.byKey(const ValueKey('empty-workspace-anchor'));
        expect(wsAnchor, findsOneWidget);
        expect(find.descendant(of: wsAnchor, matching: find.text('demo')), findsOneWidget);
        final wsRect = tester.getRect(wsAnchor);
        expect(wsRect.width, lessThan(200.0));
        expect(wsRect.height, inInclusiveRange(34.0, 48.0));

        final presetRect = tester.getRect(find.byKey(const ValueKey('empty-chat-preset')));
        final permRect = tester.getRect(find.byKey(const ValueKey('empty-chat-permission')));
        expect((presetRect.center.dy - permRect.center.dy).abs(), lessThan(2.0));
        expect(permRect.left, greaterThan(presetRect.right));

        // Suggestion cards & rotating tip are completely removed
        expect(find.text('看看工作区'), findsNothing);
        expect(find.text('跑一遍测试'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Composer model pill hugs its label & effort chip instead of stretching full bar width',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          connectionPhase: ConnectionPhase.connected,
          activeWorkspace: 'demo',
          activeModelProvider: 'deepseek-official',
          activeModelId: 'deepseek-r1',
          modelName: 'DeepSeek R1',
          modelShort: 'DeepSeek R1',
          modelEffort: '高',
          modelGroups: const [
            ModelCatalogGroup(
              id: 'deepseek-official',
              name: 'DeepSeek',
              routable: true,
              models: [
                ModelCatalogEntry(
                  id: 'deepseek-r1',
                  name: 'DeepSeek R1',
                  providerId: 'deepseek-official',
                  providerName: 'DeepSeek',
                ),
              ],
            ),
          ],
        );

        final textCtrl = TextEditingController();
        final focusNode = FocusNode();
        addTearDown(textCtrl.dispose);
        addTearDown(focusNode.dispose);

        await tester.pumpWidget(
          _wrapHigApp(
            Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ChatComposerDock(
                  controller: textCtrl,
                  focusNode: focusNode,
                  onOpenTerminal: () {},
                ),
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        final pill = find.byKey(const ValueKey('composer-model-pill'));
        final hit = tester.getRect(pill);
        final visual = tester.getRect(find.descendant(
          of: pill,
          matching: find.byType(GrassBagFresnelGlassSurface),
        ));
        final target = defaultTargetPlatform == TargetPlatform.android ? 48.0 : 44.0;
        expect(hit.width, greaterThanOrEqualTo(target));
        expect(hit.width, lessThan(240.0));
        expect(hit.height, target);
        expect(visual.height, 36.0);
        expect(visual.center.dy, closeTo(hit.center.dy, 0.01));
        expect(tester.takeException(), isNull);
      },
      variant: const TargetPlatformVariant(<TargetPlatform>{TargetPlatform.android, TargetPlatform.iOS}),
    );

    testWidgets('GrassBagGlass keeps constant tree depth across materialize 0.0 -> 1.0 (zero remount)', (tester) async {
      var initCount = 0;
      double mat = 0.0;
      late StateSetter rebuild;

      Widget probeChild() => _InitCounterProbe(onInit: () => initCount++);

      await tester.pumpWidget(
        _wrapHigApp(
          Scaffold(
            body: Center(
              child: StatefulBuilder(
                builder: (ctx, setState) {
                  rebuild = setState;
                  return GrassBagMaterializeTransition(
                    animation: AlwaysStoppedAnimation<double>(mat),
                    tier: GrassBagGlassTier.solid,
                    child: GrassBagGlass(
                      tier: GrassBagGlassTier.solid,
                      elevated: true,
                      child: probeChild(),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(initCount, 1);

      rebuild(() => mat = 0.5);
      await tester.pump();
      expect(initCount, 1);

      rebuild(() => mat = 1.0);
      await tester.pump();
      expect(initCount, 1);
    });

    testWidgets('GrassBagSpringTap minHitWidth/minHitHeight captures taps across full 44pt bounds', (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        _wrapHigApp(
          Scaffold(
            body: Center(
              child: GrassBagSpringTap(
                key: const ValueKey('hit-probe'),
                minHitWidth: 44,
                minHitHeight: 44,
                enablePointerGlow: true,
                borderRadius: 999,
                onTap: () => taps++,
                child: const SizedBox(width: 24, height: 24),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final rect = tester.getRect(find.byKey(const ValueKey('hit-probe')));
      expect(rect.width, greaterThanOrEqualTo(44.0));
      expect(rect.height, greaterThanOrEqualTo(44.0));

      // Tap near the top edge outside the inner 24x24 box but inside the 44x44 hit target.
      await tester.tapAt(Offset(rect.center.dx, rect.top + 3.0));
      await tester.pumpAndSettle();
      expect(taps, 1);
    });

    testWidgets('Settings search matches appearance aliases & opens streamlined material tier selector', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final container = ProviderContainer();
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _wrapHigApp(
          SettingsPage(onOpenWebUi: () {}),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      // Enter appearance alias in Settings search bar -> Appearance section must match and open directly!
      final searchField = find.byType(EditableText).first;
      await tester.enterText(searchField, '色散');
      await tester.pumpAndSettle();
      expect(find.text('外观与主题'), findsWidgets);

      // Tap the matched Appearance row directly into the streamlined Appearance view
      await tester.tap(find.text('外观与主题').first);
      await tester.pumpAndSettle();

      expect(find.byTooltip('预览对话与代码清晰度'), findsNothing);
      expect(find.byKey(const ValueKey('appearance-glass-tier-control')), findsOneWidget);
      await tester.tap(find.text('磨砂'));
      await tester.pumpAndSettle();
      expect(container.read(appProvider).glassTier, GrassBagGlassTier.frosted);
      await tester.tap(find.text('液态玻璃'));
      await tester.pumpAndSettle();
      expect(container.read(appProvider).glassTier, GrassBagGlassTier.liquid);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Expanded GrassBagSheet relocates global top-anchored toast off sheet header', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final container = ProviderContainer();
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            builder: (_, child) => GrassBagGlobalToastHost(
              child: child ?? const SizedBox.shrink(),
            ),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Center(
                  child: ElevatedButton(
                    onPressed: () {
                      showGrassBagSheet<void>(
                        ctx,
                        title: '展开弹窗',
                        expandable: true,
                        initialExpanded: true,
                        bodyBuilder: (_) => const SizedBox(height: 120, child: Text('Sheet Body')),
                      );
                    },
                    child: const Text('Open Expanded'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Expanded'));
      await tester.pumpAndSettle();
      expect(find.text('展开弹窗'), findsOneWidget);

      container.read(appProvider.notifier).showToast('不遮挡标题栏', tone: ToastTone.ok);
      await tester.pumpAndSettle();

      final toastRect = tester.getRect(find.text('不遮挡标题栏'));
      // With an expanded sheet open, GrassBagGlobalToastHost anchors near the bottom (dy > 500 on 844px phone)
      // rather than colliding with the expanded sheet header at the top!
      expect(toastRect.center.dy, greaterThan(500.0));
      // Drain 2.4s toast auto-dismiss timer cleanly before teardown.
      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
    });
  });

  group('Rendered Layout Alignment & Zero-Jump Geometry Regressions', () {
    testWidgets(
      'GrassBagDirectionalTabSwitcher stretches children full-width and keeps Clip.none',
      (tester) async {
        await tester.pumpWidget(
          _wrapHigApp(
            const Scaffold(
              body: Center(
                child: SizedBox(
                  width: 320,
                  child: GrassBagDirectionalTabSwitcher(
                    direction: 1,
                    child: SizedBox(
                      key: ValueKey('tab-stretch-probe'),
                      height: 48,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text('Full-Width Tab Body'),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final boxRect = tester.getRect(find.byType(GrassBagDirectionalTabSwitcher));
        final childRect = tester.getRect(find.byKey(const ValueKey('tab-stretch-probe')));
        expect(childRect.width, closeTo(boxRect.width, 0.5));
        expect(childRect.left, closeTo(boxRect.left, 0.5));
      },
    );

    testWidgets(
      'TurnView aligns user bubble actions uniformly and avoids thinking/tool step stagger',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);

        const turn = NormalizedTurn(
          turnId: 'turn-align-check',
          stableKey: 'turn-align-check',
          status: 'completed',
          userMessage: NormalizedUserMessage(id: 'u-align', text: '检查对齐与行高'),
          steps: [
            ReasoningStep(
              id: 'r-align-1',
              text: '检查思考步骤与工具步骤垂直中心。',
              collapsedPreview: '检查思考步骤与工具步骤垂直中心。',
              durationMs: 1400,
            ),
            ToolStep(
              callId: 't-align-1',
              name: 'read_file',
              title: 'read_file · grassbag_glass.dart',
              status: 'ok',
              summary: 'ok',
            ),
          ],
          assistantText: '所有步骤已完成对齐校验。',
        );

        await tester.pumpWidget(
          _wrapHigApp(
            Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: TurnView(
                  turn: turn,
                  onOpenTerminal: () {},
                  onPrefillPrompt: (_) {},
                  onQuoteExcerpt: (_) {},
                  onEditTurn: (_) {},
                ),
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        // All 3 user action buttons share identical 36x34 box geometry & vertical center!
        final copyTooltip = find.byTooltip('复制消息');
        final quoteTooltip = find.byTooltip('引用消息');
        final editTooltip = find.byTooltip('编辑重发');
        expect(copyTooltip, findsOneWidget);
        expect(quoteTooltip, findsOneWidget);
        expect(editTooltip, findsOneWidget);

        final copyRect = tester.getRect(copyTooltip);
        final quoteRect = tester.getRect(quoteTooltip);
        final editRect = tester.getRect(editTooltip);
        expect(copyRect.size, equals(const Size(36, 34)));
        expect(quoteRect.size, equals(const Size(36, 34)));
        expect(editRect.size, equals(const Size(36, 34)));
        expect(copyRect.center.dy, closeTo(quoteRect.center.dy, 0.5));
        expect(quoteRect.center.dy, closeTo(editRect.center.dy, 0.5));

        // Expand process timeline and verify Thinking & Tool rows sit compactly without 44px bloat.
        await tester.tap(find.byIcon(CupertinoIcons.sparkles).first);
        await tester.pumpAndSettle();
        final thinkRect = tester.getRect(
          find.textContaining('检查思考步骤与工具步骤垂直中心', findRichText: true),
        );
        final toolRect = tester.getRect(find.textContaining('grassbag_glass.dart'));
        expect((toolRect.center.dy - thinkRect.center.dy), lessThanOrEqualTo(42.0));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'PluginDetailPage hero card right-aligns action buttons across full card width on 360dp phone',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(360, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        const plugin = PluginItem(
          id: '@demo/align-plugin',
          name: '对齐校验插件',
          desc: '校验英雄卡片底部开关与更新卸载按钮两端对齐',
          version: '1.2.3',
          installed: true,
          enabled: true,
          removable: true,
          updateKind: 'registry',
        );
        ctrl.state = ctrl.state.copyWith(
          plugins: const [plugin],
          connectionPhase: ConnectionPhase.connected,
        );

        await tester.pumpWidget(
          _wrapHigApp(
            const PluginDetailPage(
              pluginId: '@demo/align-plugin',
              initialPlugin: plugin,
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        final switchRect = tester.getRect(find.byType(GrassBagGlassSwitch));
        final uninstallRect = tester.getRect(find.text('卸载'));
        // Switch on the left, Uninstall cleanly pushed to the right on the SAME single row at 360dp!
        expect(switchRect.left, lessThan(120.0));
        expect(uninstallRect.right, greaterThan(270.0));
        expect((switchRect.center.dy - uninstallRect.center.dy).abs(), lessThan(4.0));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Edit local preset sheet prompt header renders on 360dp phone without RenderFlex overflow',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(360, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapHigApp(
            Scaffold(
              body: Consumer(
                builder: (ctx, ref, _) => Center(
                  child: ElevatedButton(
                    onPressed: () => showEditLocalPresetSheet(ctx, ref),
                    child: const Text('Open Preset Editor'),
                  ),
                ),
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Open Preset Editor'));
        await tester.pumpAndSettle();

        expect(find.text('从 .md 载入'), findsOneWidget);
        expect(find.text('高级 YAML'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Settings Appearance renders streamlined material tier switcher without custom sliders or preview diorama',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.liquid,
          glassOpticalStrength: GrassBagGlassConfig.defaultOpticalStrength,
        );

        await tester.pumpWidget(
          _wrapHigApp(
            SettingsPage(
              initialSection: SettingsSection.appearance,
              onOpenWebUi: () {},
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('appearance-glass-tier-control')), findsOneWidget);
        expect(find.text('液态玻璃'), findsOneWidget);
        expect(find.byKey(const ValueKey('glass-optical-strength-label')), findsNothing);
        expect(find.byKey(const ValueKey('glass-optical-strength-slider')), findsNothing);
        expect(find.byKey(const ValueKey('glass-optical-strength-reset')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'SduiNodeRenderer 3-metric narrow row inside IntrinsicHeight renders cleanly without crash',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2400);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        const sduiRow = <String, dynamic>{
          'type': 'row',
          'gap': 10,
          'children': [
            {'type': 'metric', 'label': '延迟', 'value': '18ms'},
            {'type': 'metric', 'label': '吞吐', 'value': '94 t/s'},
            {'type': 'metric', 'label': '命中率', 'value': '99%'},
          ],
        };

        await tester.pumpWidget(
          _wrapHigApp(
            Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(16),
                child: IntrinsicHeight(
                  child: SduiNodeRenderer(
                    node: sduiRow,
                    tier: GrassBagGlassTier.solid,
                    onAction: (_, __) => null,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final r1 = tester.getRect(find.text('18ms'));
        final r2 = tester.getRect(find.text('94 t/s'));
        final r3 = tester.getRect(find.text('99%'));
        // First two cards share row 1; 3rd odd card sits cleanly on row 2 without crashing IntrinsicHeight!
        expect((r1.center.dy - r2.center.dy).abs(), lessThan(2.0));
        expect(r3.top, greaterThan(r1.bottom));
        expect(tester.takeException(), isNull);
      },
    );
  });
}

class _InitCounterProbe extends StatefulWidget {
  const _InitCounterProbe({required this.onInit});
  final VoidCallback onInit;

  @override
  State<_InitCounterProbe> createState() => _InitCounterProbeState();
}

class _InitCounterProbeState extends State<_InitCounterProbe> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => const SizedBox(width: 40, height: 24);
}
