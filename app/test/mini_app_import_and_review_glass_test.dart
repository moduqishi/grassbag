import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/mini_app_changes_page.dart';
import 'package:grassbag/ui/features/mini_app_import_diagnostics.dart';
import 'package:grassbag/ui/features/mini_app_review.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityScope;
import 'package:shared_preferences/shared_preferences.dart';

const _baseSource =
    'import { Text } from "scripting"; export default function App(){ return <Text>原版</Text> }';
const _nextSource =
    'import { Text } from "scripting"; export default function App(){ return <Text>新版</Text> }';

GbMiniAppPackage _samplePkg({
  String id = 'pkg-a',
  String name = '每日专注',
  String version = '1.0',
  Map<String, String>? files,
  List<String> permissions = const [],
}) =>
    GbMiniAppPackage(
      id: id,
      name: name,
      version: version,
      runtimeKind: GbMiniAppRuntimeKind.scripting,
      initialPage: 'home',
      pages: const {},
      entryFile: 'index.tsx',
      files: files ?? const {'index.tsx': _baseSource},
      permissions: permissions,
      updatedAtMs: 1,
    );

Widget _host({
  required Widget child,
  Brightness brightness = Brightness.light,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool reduceTransparency = false,
  double textScale = 1.0,
  Size size = const Size(390, 844),
  bool withParentRoute = false,
  ProviderContainer? container,
}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  Widget wrap(Widget page) => MediaQuery(
        data: MediaQueryData(
          size: size,
          padding: const EdgeInsets.only(top: 47, bottom: 34),
          viewPadding: const EdgeInsets.only(top: 47, bottom: 34),
          highContrast: highContrast,
          textScaler: TextScaler.linear(textScale),
        ),
        child: GlassAccessibilityScope(
          reduceTransparency: reduceTransparency,
          reduceMotion: false,
          child: GrassBagGlassTierScope(
            tier: tier,
            child: page,
          ),
        ),
      );

  final app = MaterialApp(
    theme: tokens.toMaterialTheme(),
    home: withParentRoute
        ? Navigator(
            onGenerateInitialRoutes: (_, __) => [
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('parent-route')),
              ),
              MaterialPageRoute<void>(builder: (_) => wrap(child)),
            ],
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('parent-route')),
            ),
          )
        : wrap(child),
  );
  if (container != null) {
    return UncontrolledProviderScope(container: container, child: app);
  }
  return app;
}

void _assertNoOpacityWrappingGlass(WidgetTester tester) {
  final glassTypes = [
    find.byType(GrassBagGlass),
    find.byType(GrassBagGlassCircleButton),
    find.byType(GrassBagGlassPillButton),
    find.byType(GrassBagNeutralGlassCard),
  ];
  for (final finder in glassTypes) {
    for (final element in finder.evaluate()) {
      final hasOpacityAncestor = find
          .ancestor(
            of: find.byElementPredicate((e) => identical(e, element)),
            matching: find.byType(Opacity),
          )
          .evaluate()
          .isNotEmpty;
      expect(
        hasOpacityAncestor,
        isFalse,
        reason: 'Glass widget ${element.widget.runtimeType} must not be wrapped in Opacity',
      );
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GbMiniAppRegistry.instance.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
  });

  testWidgets(
      'ImportDetailsPage file diffs use floating liquid glass header, neutral grouped card, spring rows and preserve binary guard',
      (tester) async {
    final prev = _samplePkg(files: const {
      'index.tsx': _baseSource,
      'removed.ts': 'export const old = 1;',
    });
    final next = _samplePkg(version: '2.0', files: const {
      'index.tsx': _nextSource,
      'added.ts': 'export const added = 2;',
      'icon.png': 'data:image/png;base64,YQ==',
    });
    final plan = MiniAppImportPlan([prev], [next]);
    Widget? opened;

    await tester.pumpWidget(_host(
      withParentRoute: true,
      child: ImportDetailsPage(
        item: plan.items.single,
        openDetails: (w) => opened = w,
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byType(AppBar), findsNothing);
    expect(find.byType(ListTile), findsNothing);
    expect(find.byType(GrassBagGlassPage), findsOneWidget);
    expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
    expect(find.byType(GrassBagGlassCircleButton), findsOneWidget);
    expect(find.byType(GrassBagNeutralGlassCard), findsOneWidget);
    expect(find.text('文件差异'), findsOneWidget);
    expect(find.text('仅本机'), findsOneWidget);
    expect(find.text('仅导入包'), findsOneWidget);
    expect(find.text('内容不同'), findsOneWidget);
    expect(find.text('仅导入包 · 二进制文件'), findsOneWidget);
    expect(find.textContaining('base64'), findsNothing);
    _assertNoOpacityWrappingGlass(tester);

    // Binary row must not trigger openDetails.
    await tester.tap(find.text('icon.png'));
    await tester.pumpAndSettle();
    expect(opened, isNull);

    // Non-binary row opens MiniAppChangesPage.
    await tester.tap(find.text('added.ts'));
    await tester.pumpAndSettle();
    expect(opened, isA<MiniAppChangesPage>());

    // Floating back circle pops back to parent route.
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.text('parent-route'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'ImportDetailsPage large issues list stays lazy and handles narrow 320px dark mode with large text',
      (tester) async {
    final issues = List.generate(60, (i) => 'index.tsx:${i + 1}: 未识别导出 extra${i + 1}');

    await tester.pumpWidget(_host(
      brightness: Brightness.dark,
      size: const Size(320, 695),
      textScale: 1.7,
      child: ImportDetailsPage(
        issues: issues,
        openDetails: (_) {},
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byType(AppBar), findsNothing);
    expect(find.byType(ListTile), findsNothing);
    expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
    expect(find.text('检查结果'), findsOneWidget);

    // Verify lazy builder does not eagerly mount item #60 before scrolling.
    final last = find.textContaining('60. index.tsx:60:', findRichText: true);
    expect(last, findsNothing);

    final scrollable = find
        .descendant(of: find.byType(ListView), matching: find.byType(Scrollable))
        .first;
    await tester.scrollUntilVisible(last, 260, scrollable: scrollable);
    await tester.pumpAndSettle();
    expect(last, findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ImportDetailsPage degrades cleanly under highContrast and reduceTransparency',
      (tester) async {
    final prev = _samplePkg(files: const {'index.tsx': _baseSource});
    final next = _samplePkg(version: '2.0', files: const {'index.tsx': _nextSource});
    final plan = MiniAppImportPlan([prev], [next]);

    await tester.pumpWidget(_host(
      brightness: Brightness.dark,
      highContrast: true,
      reduceTransparency: true,
      child: ImportDetailsPage(
        item: plan.items.single,
        openDetails: (_) {},
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
    expect(find.byType(GrassBagNeutralGlassCard), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ImportDetailButton replaces bare TextButton with neutral spring glass row',
      (tester) async {
    var tapped = 0;
    await tester.pumpWidget(_host(
      child: Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: ImportDetailButton(
              label: '查看 3 个文件差异',
              onTap: () => tapped++,
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byType(TextButton), findsNothing);
    expect(find.byType(GrassBagSpringTap), findsOneWidget);
    final surface = tester.widget<GrassBagFresnelGlassSurface>(
      find.byType(GrassBagFresnelGlassSurface),
    );
    expect(surface.innerWell, isTrue);
    expect(tester.getSize(find.byType(ImportDetailButton)).height, greaterThanOrEqualTo(48));

    await tester.tap(find.text('查看 3 个文件差异'));
    await tester.pumpAndSettle();
    expect(tapped, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'reviewMiniAppBuild uses neutral GrassBagNeutralGlassCard for _PackageReview and grouped file changes',
      (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.reset);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final prev = _samplePkg(files: const {
      'index.tsx': _baseSource,
      'notes.txt': '旧笔记',
    });
    final candidate = _samplePkg(
      version: '2.0',
      files: const {
        'index.tsx': _nextSource,
        'helper.ts': 'export const ok = true;',
      },
      permissions: const ['clipboard'],
    );
    const report = GbMiniAppTestReport(
      appId: 'pkg-a',
      appName: '每日专注',
      passed: true,
      score: 100,
      checks: [],
      syntaxErrors: [],
      runtimeErrors: [],
      consoleErrors: [],
      renderedNodeCount: 1,
      interactiveCount: 0,
      uiOutline: '',
      discoveredSkills: [],
      elapsedMs: 12,
      testedAtMs: 1,
    );
    final MiniAppBuildReview proposal = (
      previous: prev,
      candidate: candidate,
      changed: const ['index.tsx', 'helper.ts'],
      deleted: const ['notes.txt'],
      report: report,
    );

    bool? decision;
    await tester.pumpWidget(_host(
      container: container,
      size: const Size(412, 915),
      child: Consumer(
        builder: (ctx, ref, _) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () async {
                decision = await reviewMiniAppBuild(ctx, ref, proposal);
              },
              child: const Text('open-review'),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('open-review'));
    await tester.pumpAndSettle();

    expect(find.text('应用 AI 修改？'), findsOneWidget);
    expect(find.byType(ListTile), findsNothing);
    // Two neutral cards: _PackageReview + grouped file changes list.
    expect(find.byType(GrassBagNeutralGlassCard), findsNWidgets(2));
    expect(find.text('删除：notes.txt'), findsOneWidget);
    expect(find.text('修改：index.tsx'), findsOneWidget);
    expect(find.text('新增：helper.ts'), findsOneWidget);
    _assertNoOpacityWrappingGlass(tester);

    await tester.tap(find.text('修改：index.tsx'));
    await tester.pumpAndSettle();
    expect(find.byType(MiniAppChangesPage), findsOneWidget);

    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.byType(MiniAppChangesPage), findsNothing);
    expect(find.text('应用 AI 修改？'), findsOneWidget);

    final cancelBtn = find.text('暂不保存');
    await tester.ensureVisible(cancelBtn);
    await tester.pumpAndSettle();
    await tester.tap(cancelBtn);
    await tester.pumpAndSettle();
    expect(decision, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      '_ChatMiniAppTrial uses floating liquid glass header with capsule end-trial action and accessibility fallback',
      (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final pkg = _samplePkg();

    for (final cfg in const [
      (brightness: Brightness.light, hc: false, rt: false, size: Size(390, 844), scale: 1.0),
      (brightness: Brightness.dark, hc: true, rt: true, size: Size(320, 695), scale: 1.7),
    ]) {
      await tester.pumpWidget(_host(
        container: container,
        brightness: cfg.brightness,
        highContrast: cfg.hc,
        reduceTransparency: cfg.rt,
        size: cfg.size,
        textScale: cfg.scale,
        child: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  unawaited(previewChatMiniApp(
                    ctx,
                    pkg,
                    tier: GrassBagGlassTier.liquid,
                    draft: true,
                  ));
                },
                child: const Text('open-trial'),
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('open-trial'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));

      expect(find.byKey(const ValueKey('chat-miniapp-preview')), findsOneWidget);
      expect(find.byType(GrassBagGlassPage), findsOneWidget);
      expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
      expect(find.byType(GrassBagGlassCircleButton), findsOneWidget);
      expect(find.byType(GrassBagGlassPillButton), findsOneWidget);
      expect(find.byType(TextButton), findsNothing);
      expect(find.text('草稿预览 · 未保存'), findsOneWidget);
      expect(find.text('结束试用'), findsOneWidget);
      _assertNoOpacityWrappingGlass(tester);

      final pageSize = tester.getSize(find.byKey(const ValueKey('chat-miniapp-preview')));
      final viewportSize = tester.getSize(find.byKey(const ValueKey('miniapp-trial-viewport')));
      expect(viewportSize.width, pageSize.width);
      expect(viewportSize.height, greaterThan(pageSize.height * 0.8));

      await tester.tap(find.text('结束试用'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.byKey(const ValueKey('chat-miniapp-preview')), findsNothing);
      expect(tester.takeException(), isNull);
    }
  });
}
