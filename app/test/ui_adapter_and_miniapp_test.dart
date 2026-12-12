import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GbMiniAppRegistry.instance.resetForTest();
    GrassBagAppleNativeUi.enabled.value = true;
    GrassBagAppleNativeUi.macWindowFullScreen.value = false;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    GrassBagStorage.instance.resetCacheForTest();
    GbMiniAppRegistry.instance.resetForTest();
    GrassBagAppleNativeUi.enabled.value = true;
    GrassBagAppleNativeUi.macWindowFullScreen.value = false;
  });

  group('GbViewportMetrics Anti-Squish Geometry Contract', () {
    test('enforces comfortable column widths and macOS titlebar collapse across devices', () {
      const iphone = GbViewportMetrics(
        size: Size(390, 844),
        viewPadding: EdgeInsets.only(top: 59, bottom: 34),
        platform: GbPlatformKind.ios,
        isMacFullScreen: false,
      );
      expect(iphone.macTitlebarHeight, 0.0);
      expect(iphone.showDockedSidebar, isFalse);
      expect(iphone.canShowDualPanes, isFalse);
      expect(iphone.showSettingsSplitView, isFalse);

      const ipadPortrait = GbViewportMetrics(
        size: Size(820, 1180),
        viewPadding: EdgeInsets.only(top: 24, bottom: 20),
        platform: GbPlatformKind.ipados,
        isMacFullScreen: false,
      );
      expect(ipadPortrait.isIpad, isTrue);
      expect(ipadPortrait.showDockedSidebar, isTrue);
      expect(ipadPortrait.canShowDualPanes, isFalse);
      expect(ipadPortrait.showSettingsSplitView, isFalse);

      const ipadLandscape = GbViewportMetrics(
        size: Size(1194, 834),
        viewPadding: EdgeInsets.only(top: 24, bottom: 20),
        platform: GbPlatformKind.ipados,
        isMacFullScreen: false,
      );
      expect(ipadLandscape.showDockedSidebar, isTrue);
      expect(ipadLandscape.canShowDualPanes, isTrue);
      expect(ipadLandscape.showSettingsSplitView, isTrue);

      const macNarrow = GbViewportMetrics(
        size: Size(600, 560),
        viewPadding: EdgeInsets.zero,
        platform: GbPlatformKind.macos,
        isMacFullScreen: false,
      );
      expect(macNarrow.macTitlebarHeight, 28.0);
      expect(macNarrow.headerTopOffset, 34.0);
      expect(macNarrow.showDockedSidebar, isFalse);
      expect(macNarrow.showSettingsSplitView, isFalse);

      const macMedium = GbViewportMetrics(
        size: Size(900, 700),
        viewPadding: EdgeInsets.zero,
        platform: GbPlatformKind.macos,
        isMacFullScreen: false,
      );
      expect(macMedium.showDockedSidebar, isTrue);
      expect(macMedium.canShowDualPanes, isFalse);
      expect(macMedium.showSettingsSplitView, isTrue);
      final mediumSidebar = macMedium.resolveSidebarWidth(340);
      expect(900.0 - mediumSidebar, greaterThanOrEqualTo(520.0));

      const macWide = GbViewportMetrics(
        size: Size(1440, 900),
        viewPadding: EdgeInsets.zero,
        platform: GbPlatformKind.macos,
        isMacFullScreen: false,
      );
      expect(macWide.canShowDualPanes, isTrue);
      final wideSidebar = macWide.resolveSidebarWidth(300);
      final wideWorkbench = macWide.resolveWorkbenchWidth(420, sidebarOpen: true);
      expect(1440.0 - wideSidebar - wideWorkbench, greaterThanOrEqualTo(480.0));

      const macFull = GbViewportMetrics(
        size: Size(1440, 900),
        viewPadding: EdgeInsets.zero,
        platform: GbPlatformKind.macos,
        isMacFullScreen: true,
      );
      expect(macFull.macTitlebarHeight, 0.0);
      expect(macFull.headerTopOffset, 6.0);
    });
  });

  group('Decoupled UI Adapter Backend & Zero Inline Apple PlatformViews', () {
    testWidgets(
      'macOS and iOS controls render pure-Flutter Impeller Apple HIG widgets with ZERO AppKitView/UiKitView',
      (tester) async {
        for (final platform in const [TargetPlatform.macOS, TargetPlatform.iOS]) {
          debugDefaultTargetPlatformOverride = platform;
          expect(GrassBagAppleNativeUi.shouldUseInlinePlatformViews, isFalse);
          expect(FlutterImpellerUiBackend.instance.usesInlinePlatformViews, isFalse);

          var switchVal = false;
          var segIdx = 0;
          var sliderVal = 25.0;

          await tester.pumpWidget(
            GrassBagUiAdapterScope(
              backend: FlutterImpellerUiBackend.instance,
              child: MaterialApp(
                theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
                home: Scaffold(
                  body: StatefulBuilder(
                    builder: (_, setLocal) => Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          GrassBagGlassSwitch(
                            value: switchVal,
                            tier: GrassBagGlassTier.frosted,
                            onChanged: (v) => setLocal(() => switchVal = v),
                          ),
                          const SizedBox(height: 16),
                          GrassBagSegmentedControl(
                            labels: const ['全部', '待办', '已完成'],
                            selectedIndex: segIdx,
                            tier: GrassBagGlassTier.frosted,
                            onSelected: (i) => setLocal(() => segIdx = i),
                          ),
                          const SizedBox(height: 16),
                          GrassBagGlassSlider(
                            value: sliderVal,
                            min: 0,
                            max: 100,
                            tier: GrassBagGlassTier.frosted,
                            onChanged: (v) => setLocal(() => sliderVal = v),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          // Architectural invariant: ZERO inline PlatformViews on Apple platforms!
          expect(find.byType(AppKitView), findsNothing);
          expect(find.byType(UiKitView), findsNothing);
          expect(find.byType(GbAppleHigSwitch), findsOneWidget);
          expect(find.byType(GbAppleHigSegmentedControl), findsOneWidget);
          expect(find.byType(GbAppleHigSlider), findsOneWidget);

          await tester.tap(find.byType(GbAppleHigSwitch));
          await tester.pumpAndSettle();
          expect(switchVal, isTrue);

          await tester.tap(find.text('已完成'));
          await tester.pumpAndSettle();
          expect(segIdx, 2);
        }
        debugDefaultTargetPlatformOverride = null;
      },
    );

    testWidgets('GrassBagUnifiedHeader reserves macOS 28pt titlebar and keeps title dead-center', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.reset();
        debugDefaultTargetPlatformOverride = null;
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
          home: Scaffold(
            body: Stack(
              children: [
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: GrassBagUnifiedHeader(
                    title: '小程序工坊',
                    tier: GrassBagGlassTier.frosted,
                    onBack: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(GbMacTitlebarStrip), findsOneWidget);
      final backRect = tester.getRect(find.byIcon(CupertinoIcons.chevron_back));
      final titleRect = tester.getRect(find.text('小程序工坊'));

      // Back button sits cleanly below the 28pt macOS traffic lights strip
      expect(backRect.top, greaterThanOrEqualTo(28.0));
      // Title pill is symmetrically centered across the 900pt window (zero 78pt left skew!)
      expect((titleRect.center.dx - 450.0).abs(), lessThanOrEqualTo(4.0));

      // Entering Full Screen collapses the 28pt titlebar cleanly
      GrassBagAppleNativeUi.macWindowFullScreen.value = true;
      await tester.pumpAndSettle();
      final fullBackRect = tester.getRect(find.byIcon(CupertinoIcons.chevron_back));
      expect(fullBackRect.top, lessThan(backRect.top));
      debugDefaultTargetPlatformOverride = null;
    });
  });

  group('GbExpressionContext & Mini-App Protocol / Runtime', () {
    test('evaluates sandboxed templates, arithmetic, ternary, list length and fallbacks', () {
      const ctx = GbExpressionContext(
        state: {
          'count': 4,
          'done': false,
          'draft': '',
          'tasks': [
            {'title': 'A', 'done': true},
            {'title': 'B', 'done': false},
          ],
        },
        host: {'name': 'MacBook Air', 'connected': true},
        item: {'title': '编写测试', 'done': false},
        index: 1,
      );

      expect(ctx.resolve('{{state.count + 1}}'), 5);
      expect(ctx.resolveString('共 {{state.tasks.length}} 项任务'), '共 2 项任务');
      expect(ctx.resolveString('{{state.done ? "完成" : "待办"}}'), '待办');
      expect(ctx.resolveBool('{{!item.done}}'), isTrue);
      expect(ctx.resolveString('{{state.draft || "默认指令"}}'), '默认指令');
      expect(ctx.resolveString('{{host.name}} ({{index}})'), 'MacBook Air (1)');
    });

    test('validates JSON with markdown code fences and executes Mini-App actions', () async {
      final fenced = '''```grassbag-miniapp
${jsonEncode({
        'schemaVersion': 1,
        'id': 'counter-demo',
        'name': '计数器演示',
        'initialPage': 'home',
        'initialState': {
          'count': 0,
          'flag': false,
          'draft': '新任务',
          'items': [
            {'title': '旧任务', 'done': false},
          ],
        },
        'pages': {
          'home': {
            'title': '首页',
            'body': {'type': 'text', 'value': '{{state.count}}'},
          },
          'detail': {
            'title': '详情',
            'body': {'type': 'text', 'value': '详情页'},
          },
        },
      })}
```''';

      final parsed = GbMiniAppValidationResult.parseAndValidateJson(fenced);
      expect(parsed.ok, isTrue);
      expect(parsed.package, isNotNull);

      final ctrl = GbMiniAppController(package: parsed.package!, persistState: false);
      addTearDown(ctrl.dispose);

      await ctrl.executeAction(const GbUiAction(type: 'increment', target: 'count', value: 3));
      expect(ctrl.state['count'], 3);

      await ctrl.executeAction(const GbUiAction(type: 'toggle_state', target: 'flag'));
      expect(ctrl.state['flag'], isTrue);

      await ctrl.executeAction(
        const GbUiAction(
          type: 'append_item',
          target: 'items',
          value: {'title': '{{state.draft}}', 'done': false},
          payload: {'clearKey': 'draft'},
        ),
      );
      expect((ctrl.state['items'] as List).length, 2);
      expect(ctrl.state['draft'], '');

      await ctrl.executeAction(
        const GbUiAction(
          type: 'toggle_item',
          target: 'items',
          value: 0,
          payload: {'field': 'done'},
        ),
      );
      expect(((ctrl.state['items'] as List).first as Map)['done'], isTrue);

      await ctrl.executeAction(const GbUiAction(type: 'remove_item', target: 'items', value: 1));
      expect((ctrl.state['items'] as List).length, 1);

      await ctrl.executeAction(const GbUiAction(type: 'navigate', target: 'detail'));
      expect(ctrl.currentPageId, 'detail');
      expect(ctrl.canPopPage, isTrue);

      await ctrl.executeAction(const GbUiAction(type: 'pop'));
      expect(ctrl.currentPageId, 'home');

      await ctrl.executeAction(const GbUiAction(type: 'reset_state'));
      expect(ctrl.state['count'], 0);
      expect(ctrl.state['flag'], isFalse);

      // Registry import & persistence check
      final imported = await GbMiniAppRegistry.instance.importFromJson(fenced);
      expect(imported.ok, isTrue);
      expect(GbMiniAppRegistry.instance.customApps.any((a) => a.id == 'counter-demo'), isFalse);
      final installed = await GbMiniAppRegistry.instance.installReviewed([imported.package!]);
      expect(installed.single.id, isNot('counter-demo'));
      expect(
          GbMiniAppRegistry.instance.findById(installed.single.id)?.name, imported.package!.name);
    });

    testWidgets(
      'MiniAppsCenterPage and Focus Todo Mini-App render cleanly on iPhone and macOS with zero overflow',
      (tester) async {
        for (final entry in const [
          (TargetPlatform.iOS, Size(390, 844)),
          (TargetPlatform.macOS, Size(1024, 720)),
        ]) {
          debugDefaultTargetPlatformOverride = entry.$1;
          tester.view.physicalSize = entry.$2;
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                appProvider.overrideWith((ref) {
                  final ctrl = GrassBagController();
                  ctrl.setGlassTier(GrassBagGlassTier.frosted);
                  return ctrl;
                }),
              ],
              child: GrassBagUiAdapterScope(
                backend: FlutterImpellerUiBackend.instance,
                child: MediaQuery(
                  data: MediaQueryData(size: entry.$2),
                  child: MaterialApp(
                    key: ValueKey('miniapps-${entry.$1.name}'),
                    theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark)
                        .toMaterialTheme(),
                    builder: (_, child) =>
                        GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
                    home: const MiniAppsCenterPage(),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.text('小程序工坊'), findsWidgets);
          expect(find.text('原生待办与专注看板'), findsOneWidget);
          expect(find.byType(AppKitView), findsNothing);
          expect(find.byType(UiKitView), findsNothing);

          // Launch Focus Todo Mini-App and test multi-page navigation!
          await tester.tap(find.text('原生待办与专注看板'));
          await tester.pumpAndSettle();

          expect(find.text('今日专注工作台'), findsOneWidget);
          expect(find.text('专注设置'), findsOneWidget);

          await tester.tap(find.text('专注设置'));
          await tester.pumpAndSettle();
          expect(find.text('专注参数'), findsOneWidget);
          expect(find.text('返回任务清单'), findsOneWidget);
        }

        tester.view.reset();
        debugDefaultTargetPlatformOverride = null;
      },
    );
  });

  group('macOS Local DSH Desktop URI Policy', () {
    test('allows loopback and local LAN pairing URIs on macOS without false self-device rejection', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);

      expect(ctrl.selfDeviceGuidanceForUri(Uri.parse('http://127.0.0.1:3081')), isNull);
      expect(ctrl.selfDeviceGuidanceForUri(Uri.parse('http://localhost:3080')), isNull);
      expect(ctrl.selfDeviceGuidanceForUri(Uri.parse('http://192.168.1.42:3081')), isNull);
      debugDefaultTargetPlatformOverride = null;
    });
  });
}
