import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui_adapter/mini_app_launch_route.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_modern_components.dart';
import 'package:grassbag/ui_adapter/scripting_navigation_shell.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RecordingNavigatorObserver extends NavigatorObserver {
  final List<Route<dynamic>> pushedRoutes = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushedRoutes.add(route);
    super.didPush(route, previousRoute);
  }
}

void _configureMobileViewport(
  WidgetTester tester, {
  Size size = const Size(390, 844),
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Widget _wrapMiniAppHost(
  Widget child, {
  Brightness brightness = Brightness.light,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
  ProviderContainer? container,
  List<NavigatorObserver> observers = const <NavigatorObserver>[],
}) {
  final theme =
      GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  final app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    navigatorObservers: observers,
    builder: (ctx, inner) => GrassBagGlassTierScope(
      tier: tier,
      child: GlassAccessibilityScope(
        child: GrassBagGlobalToastHost(
          child: inner ?? const SizedBox.shrink(),
        ),
      ),
    ),
    home: child,
  );
  if (container != null) {
    return UncontrolledProviderScope(container: container, child: app);
  }
  return ProviderScope(child: app);
}

Future<void> _settleFrames(
  WidgetTester tester, {
  int count = 6,
  Duration step = const Duration(milliseconds: 80),
}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(step);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GbMiniAppRegistry.instance.resetForTest();
    await GrassBagStorage.instance.clearMiniAppKv('calm-breath');
    await GrassBagStorage.instance.clearMiniAppKv('page-pick');
    await GrassBagStorage.instance.clearMiniAppKv('pulse-habits');
  });

  group('Flagship Mini-App Showcase Catalog & Skill v5.0 Compliance', () {
    test('registers 澄息, 拾页, and 脉搏 at the top of built-in catalog with valid metadata', () {
      expect(kFlagshipMiniApps.length, 3);
      expect(
        kFlagshipMiniApps.map((a) => a.id).toList(),
        <String>['calm-breath', 'page-pick', 'pulse-habits'],
      );
      expect(
        GbMiniAppRegistry.instance.builtInApps.take(3).map((a) => a.id).toList(),
        <String>['calm-breath', 'page-pick', 'pulse-habits'],
      );
      expect(GbMiniAppRegistry.instance.flagshipApps, hasLength(3));

      expect(isFlagshipMiniAppId('calm-breath'), isTrue);
      expect(isFlagshipMiniAppId('page-pick'), isTrue);
      expect(isFlagshipMiniAppId('pulse-habits'), isTrue);
      expect(isFlagshipMiniAppId('unknown-app'), isFalse);
      expect(flagshipMiniAppMetaForId('unknown-app'), isNull);
      expect(findFlagshipMiniAppById('calm-breath')?.name, '澄息');
      expect(findFlagshipMiniAppById('page-pick')?.name, '拾页');
      expect(findFlagshipMiniAppById('pulse-habits')?.name, '脉搏');
      expect(findFlagshipMiniAppById('unknown-app'), isNull);

      final expectedPresets = <String, MiniAppThemePreset>{
        'calm-breath': MiniAppThemePreset.liquidGlass,
        'page-pick': MiniAppThemePreset.editorial,
        'pulse-habits': MiniAppThemePreset.minimalFlat,
      };

      for (final pkg in kFlagshipMiniApps) {
        expect(pkg.builtIn, isTrue);
        expect(pkg.isScripting, isTrue);
        expect(pkg.entryFile, 'index.tsx');
        expect(pkg.permissions, <String>['storage', 'haptics']);
        expect(pkg.theme?.preset, expectedPresets[pkg.id]);
        expect(pkg.theme?.allowUserOverride, isTrue);
        expect(pkg.files.keys, containsAll(<String>['script.json', 'data.ts', 'index.tsx']));

        // Validate script.json structure matches package declaration
        final rawJson = jsonDecode(pkg.files['script.json']!) as Map<String, dynamic>;
        expect(rawJson['id'], pkg.id);
        expect(rawJson['name'], pkg.name);
        expect(rawJson['entryFile'], 'index.tsx');
        final themeJson = rawJson['theme'] as Map<String, dynamic>;
        expect(themeJson['preset'], expectedPresets[pkg.id]!.name);
        expect(themeJson['allowUserOverride'], isTrue);

        // Zero user-visible DSH hardcoding
        expect(pkg.name, isNot(contains('DSH')));
        expect(pkg.subtitle, isNot(contains('DSH')));
        for (final content in pkg.files.values) {
          expect(content, isNot(contains('DSH')));
        }
      }
    });

    test('all 3 flagship apps pass GbMiniAppTestRunner.runFullSuite with custom runTests()', () async {
      for (final pkg in kFlagshipMiniApps) {
        final report = await GbMiniAppTestRunner.runFullSuite(pkg);
        expect(
          report.passed,
          isTrue,
          reason: '${pkg.id} failed full suite:\n${report.toAiFeedbackMarkdown()}',
        );
        expect(report.syntaxErrors, isEmpty, reason: '${pkg.id} syntax errors');
        expect(report.runtimeErrors, isEmpty, reason: '${pkg.id} runtime errors');
        expect(report.consoleErrors, isEmpty, reason: '${pkg.id} console errors');
        expect(report.renderedNodeCount, greaterThan(8), reason: '${pkg.id} rendered nodes');
        expect(report.interactiveCount, greaterThan(0), reason: '${pkg.id} interactive count');
        final customChecks = report.checks
            .where((c) => c.stage == 'custom_test' || c.id.contains('custom_test'))
            .toList();
        expect(
          customChecks,
          isNotEmpty,
          reason: '${pkg.id} should execute exported runTests() (checks: ${report.checks.map((c) => '${c.stage}:${c.id}:${c.status}').join(', ')})',
        );
        for (final check in customChecks) {
          expect(check.isPass, isTrue, reason: '${pkg.id} runTests failed: ${check.detail}');
        }
      }
    });
  });

  group('Flagship Standalone Runtime & Persistence', () {
    testWidgets('澄息 (CalmBreath) renders liquidGlass 3-tab app, breath sheet, and persists mindfulness stats',
        (tester) async {
      _configureMobileViewport(tester);
      final pkg = findFlagshipMiniAppById('calm-breath')!;

      await tester.pumpWidget(
        _wrapMiniAppHost(
          GbMiniAppHostRunner(package: pkg),
        ),
      );
      await _settleFrames(tester, count: 8);
      expect(tester.takeException(), isNull);

      // Tab 1: Soundscapes with MediaCard, AudioPlayerBar, and 3-tab floating glass TabBar
      expect(find.byType(ScriptingFloatingGlassTabBar), findsOneWidget);
      expect(find.byType(ScriptingMediaCard), findsOneWidget);
      expect(find.byType(ScriptingAudioPlayerBar), findsOneWidget);
      expect(find.text('声景'), findsOneWidget);
      expect(find.text('呼吸'), findsOneWidget);
      expect(find.text('统计'), findsOneWidget);
      expect(find.text('松林微雨'), findsWidgets);

      // Switch soundscape track -> ToastBanner feedback
      await tester.ensureVisible(find.text('海浪潮汐'));
      await tester.tap(find.text('海浪潮汐'));
      await _settleFrames(tester);
      expect(find.byType(ScriptingToastBanner), findsOneWidget);
      expect(find.textContaining('海浪潮汐'), findsWidgets);

      // Switch to Tab 2 (呼吸) and open 0.95-depth Sheet
      await tester.tap(find.text('呼吸'));
      await _settleFrames(tester);
      expect(find.text('4-7-8 放松呼吸'), findsOneWidget);

      await tester.ensureVisible(find.text('开始呼吸引导'));
      await tester.tap(find.text('开始呼吸引导'));
      await _settleFrames(tester);
      expect(find.byType(ScriptingInteractiveSheet), findsOneWidget);
      expect(find.text('下一节拍'), findsOneWidget);

      // Advance one breath phase & dismiss sheet
      await tester.tap(find.text('下一节拍'));
      await _settleFrames(tester);
      expect(find.textContaining('屏息'), findsWidgets);
      await tester.tap(find.text('收起引导'));
      await _settleFrames(tester);

      // Switch to Tab 3 (统计), check AnimatedNumber, log 10 minutes
      await tester.tap(find.text('统计'));
      await _settleFrames(tester);
      expect(find.byType(ScriptingAnimatedNumber), findsNWidgets(2));
      expect(find.textContaining('185'), findsWidgets);

      await tester.ensureVisible(find.text('记 10 分钟'));
      await tester.tap(find.text('记 10 分钟'));
      await _settleFrames(tester, count: 10);
      expect(find.textContaining('195'), findsWidgets);
      expect(tester.takeException(), isNull);

      // Cold remount in Dark mode -> verify Storage persisted 195 minutes cleanly
      await tester.pumpWidget(
        _wrapMiniAppHost(
          GbMiniAppHostRunner(
            key: const ValueKey('calm-remount-dark'),
            package: pkg,
          ),
          brightness: Brightness.dark,
        ),
      );
      await _settleFrames(tester, count: 8);
      await tester.tap(find.text('统计'));
      await _settleFrames(tester, count: 8);
      expect(find.textContaining('195'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('拾页 (PagePick) renders editorial warm-paper UI, ReorderableList, detail nav, empty state & sheet persistence',
        (tester) async {
      _configureMobileViewport(tester);
      final pkg = findFlagshipMiniAppById('page-pick')!;

      await tester.pumpWidget(
        _wrapMiniAppHost(
          GbMiniAppHostRunner(package: pkg),
        ),
      );
      await _settleFrames(tester, count: 8);
      expect(tester.takeException(), isNull);

      // Verify editorial components: Liquid Glass filter pills, ReorderableList, FloatingActionBar
      expect(find.byType(GrassBagGlassPillButton), findsWidgets);
      expect(find.byType(ScriptingReorderableList), findsOneWidget);
      expect(find.byType(ScriptingFloatingActionBar), findsOneWidget);
      expect(find.textContaining('设计中的设计'), findsOneWidget);

      // Tap excerpt card -> push detail page via NavigationStack
      await tester.tap(find.textContaining('设计中的设计'));
      await _settleFrames(tester, count: 8);
      expect(find.text('批注与阅读线索'), findsOneWidget);
      expect(find.byKey(const ValueKey('scripting-nav-breadcrumb-back')), findsOneWidget);

      // Pop back via breadcrumb button
      await tester.tap(find.byKey(const ValueKey('scripting-nav-breadcrumb-back')));
      await _settleFrames(tester, count: 8);
      expect(find.byType(ScriptingReorderableList), findsOneWidget);

      // Scroll horizontal pills to '待读清单' -> verify frameless EmptyState
      final wishlistPill = find.text('待读清单');
      await tester.ensureVisible(wishlistPill);
      await tester.tap(wishlistPill);
      await _settleFrames(tester);
      expect(find.byType(ScriptingEmptyState), findsOneWidget);
      expect(find.text('此处尚且留白'), findsOneWidget);

      // Tap '查看全部' to restore list
      await tester.ensureVisible(find.text('查看全部'));
      await tester.tap(find.text('查看全部'));
      await _settleFrames(tester);
      expect(find.byType(ScriptingReorderableList), findsOneWidget);

      // Open FloatingActionBar composer sheet, add a new excerpt, and verify persistence across remount
      await tester.ensureVisible(find.text('记录书摘'));
      await tester.tap(find.text('记录书摘'));
      await _settleFrames(tester);
      expect(find.byType(ScriptingInteractiveSheet), findsOneWidget);

      final textFields = find.byType(EditableText);
      expect(textFields, findsNWidgets(2));
      await tester.enterText(textFields.at(0), '万物皆有裂痕，那是光照进来的地方。');
      await tester.enterText(textFields.at(1), '颂歌 · 莱昂纳德·科恩');
      await _settleFrames(tester);

      await tester.ensureVisible(find.text('收录书摘'));
      await tester.tap(find.text('收录书摘'));
      await _settleFrames(tester, count: 8);
      expect(find.textContaining('颂歌'), findsWidgets);
      expect(tester.takeException(), isNull);

      // Remount in Dark mode -> verify new excerpt persisted
      await tester.pumpWidget(
        _wrapMiniAppHost(
          GbMiniAppHostRunner(
            key: const ValueKey('pagepick-remount-dark'),
            package: pkg,
          ),
          brightness: Brightness.dark,
        ),
      );
      await _settleFrames(tester, count: 8);
      expect(find.textContaining('颂歌'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('脉搏 (PulseHabits) renders minimalFlat 3-tab app, check-in + undo toast, ReorderableList & persistence',
        (tester) async {
      _configureMobileViewport(tester);
      final pkg = findFlagshipMiniAppById('pulse-habits')!;

      await tester.pumpWidget(
        _wrapMiniAppHost(
          GbMiniAppHostRunner(package: pkg),
        ),
      );
      await _settleFrames(tester, count: 8);
      expect(tester.takeException(), isNull);

      // Verify 3 tabs (今日 / 趋势 / 清单) + AnimatedNumber KPIs (50%, 18 天)
      expect(find.byType(ScriptingFloatingGlassTabBar), findsOneWidget);
      expect(find.text('今日'), findsOneWidget);
      expect(find.text('趋势'), findsOneWidget);
      expect(find.text('清单'), findsOneWidget);
      expect(find.byType(ScriptingAnimatedNumber), findsNWidgets(2));
      expect(find.textContaining('50%'), findsWidgets);

      // Toggle an unchecked habit -> completion rate jumps to 75% + ToastBanner with 撤销
      final checkButtons = find.text('打卡');
      expect(checkButtons, findsNWidgets(2));
      await tester.ensureVisible(checkButtons.first);
      await tester.tap(checkButtons.first);
      await _settleFrames(tester, count: 10);
      expect(find.byType(ScriptingToastBanner), findsOneWidget);
      expect(find.text('撤销'), findsOneWidget);
      expect(find.textContaining('75%'), findsWidgets);

      // Tap 撤销 -> reverts back to 50%
      // Scroll back to top so ToastBanner clears the floating nav bar, then undo check-in
      await tester.drag(find.byType(SingleChildScrollView).first, const Offset(0, 320));
      await _settleFrames(tester, count: 4);
      await tester.tap(find.text('撤销'));
      await _settleFrames(tester, count: 10);
      expect(find.textContaining('50%'), findsWidgets);

      // Check in again so 75% persists
      await tester.ensureVisible(find.text('打卡').first);
      await tester.tap(find.text('打卡').first);
      await _settleFrames(tester, count: 10);
      expect(find.textContaining('75%'), findsWidgets);

      // Switch to Tab 2 (趋势) -> verify chart & streak progress
      await tester.tap(find.text('趋势'));
      await _settleFrames(tester);
      expect(find.text('近 7 日完成率（%）'), findsOneWidget);
      expect(find.text('习惯连胜进度'), findsOneWidget);

      // Switch to Tab 3 (清单) -> verify ReorderableList & FloatingActionBar
      await tester.tap(find.text('清单'));
      await _settleFrames(tester);
      expect(find.byType(ScriptingReorderableList), findsOneWidget);
      expect(find.byType(ScriptingFloatingActionBar), findsOneWidget);

      // Open 新建习惯 sheet & create a new habit
      await tester.ensureVisible(find.text('新增习惯'));
      await tester.tap(find.text('新增习惯'));
      await _settleFrames(tester);
      expect(find.byType(ScriptingInteractiveSheet), findsOneWidget);

      final inputs = find.byType(EditableText);
      expect(inputs, findsNWidgets(2));
      await tester.enterText(inputs.at(0), '晚间复盘 10 分钟');
      await tester.enterText(inputs.at(1), '记录 3 件收获');
      await _settleFrames(tester);
      await tester.ensureVisible(find.text('创建习惯'));
      await tester.tap(find.text('创建习惯'));
      await _settleFrames(tester, count: 8);
      expect(find.text('晚间复盘 10 分钟'), findsWidgets);
      expect(tester.takeException(), isNull);

      // Remount in Dark mode -> verify new habit & checked state persisted
      await tester.pumpWidget(
        _wrapMiniAppHost(
          GbMiniAppHostRunner(
            key: const ValueKey('pulse-remount-dark'),
            package: pkg,
          ),
          brightness: Brightness.dark,
        ),
      );
      await _settleFrames(tester, count: 8);
      expect(find.text('晚间复盘 10 分钟'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('supports live user theme override in host runner appearance menu', (tester) async {
      _configureMobileViewport(tester);
      final pkg = findFlagshipMiniAppById('page-pick')!;

      await tester.pumpWidget(
        _wrapMiniAppHost(
          GbMiniAppHostRunner(package: pkg),
        ),
      );
      await _settleFrames(tester, count: 8);

      // Initial resolved theme should be editorial
      final initialScope = tester.widget<MiniAppThemeScope>(
        find.byType(MiniAppThemeScope).first,
      );
      expect(initialScope.theme.preset, MiniAppThemePreset.editorial);

      // Open floating capsule menu -> 外观与显示 -> switch to 液态玻璃 & 深色
      await tester.tap(find.byTooltip('小程序菜单'));
      await _settleFrames(tester);
      await tester.ensureVisible(find.text('外观与显示'));
      await tester.tap(find.text('外观与显示'));
      await _settleFrames(tester);

      final glassPreset = find.byKey(const ValueKey('mini_app_preset_liquidGlass'));
      await tester.ensureVisible(glassPreset);
      await tester.tap(glassPreset);
      await _settleFrames(tester);
      await tester.ensureVisible(find.text('深色'));
      await tester.tap(find.text('深色'));
      await _settleFrames(tester, count: 6);

      final updatedScope = tester.widget<MiniAppThemeScope>(
        find.byType(MiniAppThemeScope).first,
      );
      expect(updatedScope.theme.preset, MiniAppThemePreset.liquidGlass);
      expect(updatedScope.theme.brightness, Brightness.dark);
      expect(tester.takeException(), isNull);
    });
  });

  group('MiniAppsCenterPage Flagship Section Integration', () {
    testWidgets('displays 3 flagship entries cleanly, respects filters, and launches via GrassBagMiniAppRoute',
        (tester) async {
      _configureMobileViewport(tester);
      final ctrl = GrassBagController();
      ctrl.setGlassTier(GrassBagGlassTier.frosted);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);
      final observer = _RecordingNavigatorObserver();

      await tester.pumpWidget(
        _wrapMiniAppHost(
          const MiniAppsCenterPage(),
          container: container,
          observers: <NavigatorObserver>[observer],
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.text('官方标杆样板'), findsOneWidget);
      expect(find.byKey(const ValueKey('miniapp-card-calm-breath')), findsOneWidget);
      expect(find.byKey(const ValueKey('miniapp-card-page-pick')), findsOneWidget);
      expect(find.byKey(const ValueKey('miniapp-card-pulse-habits')), findsOneWidget);
      expect(find.text('澄息'), findsOneWidget);
      expect(find.text('拾页'), findsOneWidget);
      expect(find.text('脉搏'), findsOneWidget);
      expect(find.text('液态玻璃'), findsOneWidget);
      expect(find.text('杂志暖纸'), findsOneWidget);
      expect(find.text('极简平面'), findsOneWidget);

      // Filter to 声明式 JSON -> flagship TSX trio hides cleanly
      await tester.tap(find.text('声明式 JSON'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('官方标杆样板'), findsNothing);
      expect(find.byKey(const ValueKey('miniapp-card-calm-breath')), findsNothing);

      // Filter back to Scripting TSX -> flagship trio visible again
      await tester.tap(find.text('Scripting TSX'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('官方标杆样板'), findsOneWidget);

      // Tap 拾页 card -> launches via GrassBagMiniAppRoute
      await tester.ensureVisible(find.byKey(const ValueKey('miniapp-card-page-pick')));
      await tester.tap(find.byKey(const ValueKey('miniapp-card-page-pick')));
      await _settleFrames(tester, count: 8);
      expect(tester.takeException(), isNull);
      expect(
        observer.pushedRoutes.any((r) => r is GrassBagMiniAppRoute<void>),
        isTrue,
      );
    });
  });

  group('Real Hardware Liquid Glass Engine Integration (M3-D v2)', () {
    testWidgets(
      '澄息 mounts real KyantLiquidGlass/GrassBagGlass across Dock, SegmentedControl, AudioPlayerBar, Stepper, Switch, Slider, Capsule, and Sheet',
      (tester) async {
        _configureMobileViewport(tester);
        GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
        addTearDown(() => GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null);

        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.liquid);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        final pkg = findFlagshipMiniAppById('calm-breath')!;
        await tester.pumpWidget(
          _wrapMiniAppHost(
            GbMiniAppHostRunner(package: pkg),
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            container: container,
          ),
        );
        await _settleFrames(tester, count: 8);
        expect(tester.takeException(), isNull);

        // 1. Floating iOS 26/27 Liquid Glass Dock mounts real KyantInteractiveGlassSurface + KyantLiquidGlass droplet
        final dockFinder = find.byKey(const ValueKey('scripting-floating-tab-bar'));
        expect(dockFinder, findsOneWidget);
        expect(
          find.descendant(of: dockFinder, matching: find.byType(KyantInteractiveGlassSurface)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: dockFinder, matching: find.byType(KyantLiquidGlass)),
          findsOneWidget,
        );

        // 2. Top-right floating capsule mounts real GrassBagGlass -> KyantLiquidGlass
        final capsuleFinder = find.byKey(const ValueKey('mini_app_top_right_capsule'));
        expect(capsuleFinder, findsOneWidget);
        expect(
          find.descendant(of: find.byType(MiniAppFloatingCapsule), matching: find.byType(GrassBagGlass)),
          findsOneWidget,
        );

        // 3. AudioPlayerBar, Slider, and Toggle mount real GrassBagGlass / GrassBagGlassSlider / GrassBagGlassSwitch
        final audioFinder = find.byType(ScriptingAudioPlayerBar);
        expect(audioFinder, findsOneWidget);
        expect(
          find.descendant(of: audioFinder, matching: find.byType(GrassBagGlass)),
          findsOneWidget,
        );
        expect(find.byType(GrassBagGlassSlider), findsWidgets);
        expect(find.byType(GrassBagGlassSwitch), findsWidgets);

        // 4. Switch to 呼吸 tab -> SegmentedControl mounts real GrassBagSegmentedControl / KyantLiquidSegmentedControl, Stepper mounts GrassBagGlass
        await tester.tap(find.text('呼吸'));
        await _settleFrames(tester, count: 6);
        final segFinder = find.byType(ScriptingIos27SegmentedControl);
        expect(segFinder, findsOneWidget);
        expect(
          find.descendant(of: segFinder, matching: find.byType(GrassBagSegmentedControl)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: segFinder, matching: find.byType(KyantLiquidSegmentedControl)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: find.byType(GbAppleHigStepper), matching: find.byType(GrassBagGlass)),
          findsOneWidget,
        );

        // 5. Open breath Sheet -> InteractiveSheet mounts real GrassBagGlass
        await tester.ensureVisible(find.text('开始呼吸引导'));
        await tester.tap(find.text('开始呼吸引导'));
        await _settleFrames(tester, count: 6);
        final sheetFinder = find.byKey(const ValueKey('scripting-interactive-sheet-surface'));
        expect(sheetFinder, findsOneWidget);
        expect(
          find.descendant(of: sheetFinder, matching: find.byType(GrassBagGlass)),
          findsWidgets,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '拾页 (editorial) and 脉搏 (minimalFlat) preserve content surfaces while mounting real Liquid Glass on Dock, FloatingActionBar, Capsules, Chips, and Back Pill',
      (tester) async {
        _configureMobileViewport(tester);
        GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
        addTearDown(() => GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null);

        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.liquid);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        // 1. 拾页 (editorial): real Liquid Glass FloatingActionBar, Chips, Capsule, and pushed Back Pill / Title Capsule
        final pagePick = findFlagshipMiniAppById('page-pick')!;
        await tester.pumpWidget(
          _wrapMiniAppHost(
            GbMiniAppHostRunner(package: pagePick),
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            container: container,
          ),
        );
        await _settleFrames(tester, count: 8);
        expect(tester.takeException(), isNull);

        expect(
          find.descendant(
            of: find.byType(ScriptingFloatingActionBar),
            matching: find.byType(GrassBagGlass),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(MiniAppFloatingCapsule),
            matching: find.byType(GrassBagGlass),
          ),
          findsOneWidget,
        );
        expect(find.byType(GrassBagGlassPillButton), findsWidgets);

        // Push reading detail page -> verify real Liquid Glass breadcrumb back pill & inline title capsule
        await tester.tap(find.textContaining('留白并非空无一物').first);
        await _settleFrames(tester, count: 8);
        expect(
          find.byKey(const ValueKey('scripting-nav-breadcrumb-back')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('scripting-collapsible-nav-title-capsule')),
            matching: find.byType(GrassBagGlass),
          ),
          findsOneWidget,
        );

        // 2. 脉搏 (minimalFlat): real Liquid Glass Dock + FloatingActionBar + Capsule
        final pulse = findFlagshipMiniAppById('pulse-habits')!;
        await tester.pumpWidget(
          _wrapMiniAppHost(
            GbMiniAppHostRunner(
              key: const ValueKey('pulse-liquid-verify'),
              package: pulse,
            ),
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            container: container,
          ),
        );
        await _settleFrames(tester, count: 8);
        expect(tester.takeException(), isNull);

        final pulseDock = find.byKey(const ValueKey('scripting-floating-tab-bar'));
        expect(pulseDock, findsOneWidget);
        expect(
          find.descendant(of: pulseDock, matching: find.byType(KyantInteractiveGlassSurface)),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(ScriptingFloatingActionBar),
            matching: find.byType(GrassBagGlass),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(MiniAppFloatingCapsule),
            matching: find.byType(GrassBagGlass),
          ),
          findsOneWidget,
        );
      },
    );
  });
}
