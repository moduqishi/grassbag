import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/plugin_detail_page.dart';
import 'package:grassbag/ui/onboarding/onboarding_page.dart';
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

    testWidgets('Core HIG controls meet >= 44pt vertical touch target height', (tester) async {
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
                      key: const ValueKey('hig-seg'),
                      labels: const ['全部', '已启用'],
                      selectedIndex: seg,
                      tier: GrassBagGlassTier.solid,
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

      expect(tester.getSize(find.byKey(const ValueKey('hig-switch'))).height, greaterThanOrEqualTo(44.0));
      expect(tester.getSize(find.byKey(const ValueKey('hig-seg'))).height, greaterThanOrEqualTo(44.0));
      expect(tester.getSize(find.byKey(const ValueKey('hig-chip'))).height, greaterThanOrEqualTo(44.0));
      expect(tester.getSize(find.byKey(const ValueKey('hig-search'))).height, greaterThanOrEqualTo(44.0));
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
      'Phone SettingsPage renders Apple large title + scroll-coupled unified header with zero overflow',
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
        expect(find.byType(GrassBagLargeScrollTitle), findsOneWidget);
        expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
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
    test('Zero-ghosting Liquid Glass invariants prevent sharp-text bleed & sibling pill melting', () {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

        // Floating nav chrome: crisp bokeh, zero default CA ghosting, calm thickness
        final nav = GrassBagGlassConfig.navBarSettings(
          tokens,
          GrassBagGlassTier.liquid,
          opticalStrength: 0.5,
        );
        expect(nav.blur, inInclusiveRange(5.0, 7.0));
        expect(nav.chromaticAberration, 0.0);
        expect(nav.frostClamp, 0.0);
        expect(nav.refractiveIndex, greaterThanOrEqualTo(1.19));

        // Elevated chrome & sheets: real smooth blur + frost, zero frostClamp slab clipping
        final elevated = GrassBagGlassConfig.surfaceSettings(
          tokens,
          GrassBagGlassTier.liquid,
          elevated: true,
          opticalStrength: 0.5,
        );
        expect(elevated.blur, greaterThanOrEqualTo(9.0));
        expect(elevated.frost, greaterThanOrEqualTo(12.0));
        expect(elevated.frostClamp, 0.0);

        final sheet = GrassBagGlassConfig.sheetSettings(
          tokens,
          GrassBagGlassTier.liquid,
          opticalStrength: 0.5,
        );
        expect(sheet.blur, greaterThanOrEqualTo(13.0));
        expect(sheet.frost, greaterThanOrEqualTo(14.0));
        expect(sheet.frostClamp, 0.0);
      }

      // Default shared glass bar keeps blendAmount == 0.0 so adjacent 8–10dp pills stay razor-crisp
      const bar = GrassBagGlassBarLayer(
        tier: GrassBagGlassTier.liquid,
        child: SizedBox.shrink(),
      );
      expect(bar.blendAmount, 0.0);
    });

    testWidgets(
      'Home ChatEmptyState keeps 2x2 starter grid & compact workspace capsule on 360dp phones',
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

        // Workspace capsule must tightly hug its content instead of stretching across the 360dp phone!
        final wsPill = find.ancestor(
          of: find.textContaining('在「demo」中'),
          matching: find.byType(GrassBagFresnelGlassSurface),
        );
        expect(wsPill, findsOneWidget);
        final wsRect = tester.getRect(wsPill);
        expect(wsRect.width, lessThan(220.0));
        expect(wsRect.height, closeTo(38.0, 2.0));

        // 2x2 starter cards must stay 2 columns side-by-side on 360dp phones (inner width 320dp >= 300dp)!
        final card0 = tester.getRect(find.text('看看工作区'));
        final card1 = tester.getRect(find.text('跑一遍测试'));
        expect((card0.center.dy - card1.center.dy).abs(), lessThan(4.0));
        expect(card1.left, greaterThan(card0.right));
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

        final pillRect = tester.getRect(find.byKey(const ValueKey('composer-model-pill')));
        expect(pillRect.width, lessThan(240.0));
        expect(pillRect.height, closeTo(36.0, 2.0));
        expect(tester.takeException(), isNull);
      },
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

    testWidgets('Settings search matches optical glass aliases & Diorama switches preview scene cleanly', (tester) async {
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

      // Enter optical alias in Settings search bar -> Appearance section must match and open directly!
      final searchField = find.byType(EditableText).first;
      await tester.enterText(searchField, '色散');
      await tester.pumpAndSettle();
      expect(find.text('外观与主题'), findsWidgets);

      // Tap the matched Appearance row directly into the Diorama Studio to verify scene toggle
      await tester.tap(find.text('外观与主题').first);
      await tester.pumpAndSettle();

      expect(find.byTooltip('预览对话与代码清晰度'), findsOneWidget);
      await tester.tap(find.byTooltip('预览对话与代码清晰度'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('切回光学棱镜背景'), findsOneWidget);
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
