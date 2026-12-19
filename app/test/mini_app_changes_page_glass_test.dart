import 'dart:ui' show ImageFilter;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/mini_app_changes_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityScope;

Widget _hostPage({
  required String path,
  String? before,
  String? after,
  Brightness brightness = Brightness.light,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool reduceTransparency = false,
  double textScale = 1.0,
  bool withParentRoute = false,
}) {
  final page = MiniAppChangesPage(path: path, before: before, after: after);
  final wrapped = MediaQuery(
    data: MediaQueryData(
      size: withParentRoute ? const Size(390, 844) : const Size(390, 844),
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

  return MaterialApp(
    theme: GrassBagTokens.resolve(
      GrassBagAccent.teal,
      brightness,
      highContrast: highContrast,
    ).toMaterialTheme(),
    home: withParentRoute
        ? Navigator(
            onGenerateInitialRoutes: (_, __) => [
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('parent-route')),
              ),
              MaterialPageRoute<void>(builder: (_) => wrapped),
            ],
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('parent-route')),
            ),
          )
        : wrapped,
  );
}

(String before, String after) _multiHunkSample() {
  final lines = List.generate(30, (i) => 'const row$i = "value-$i";');
  final next = List<String>.of(lines)
    ..[3] = 'const row3 = "updated-3";'
    ..[20] = 'const row20 = "updated-20";';
  return (lines.join('\n'), next.join('\n'));
}

void main() {
  testWidgets(
      'uses floating GrassBagUnifiedHeader with circular glass actions instead of Material AppBar',
      (tester) async {
    final (before, after) = _multiHunkSample();
    await tester.pumpWidget(_hostPage(
      path: 'src/features/timer/SessionCard.tsx',
      before: before,
      after: after,
      withParentRoute: true,
    ));
    await tester.pumpAndSettle();

    expect(find.byType(AppBar), findsNothing);
    expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
    expect(find.byType(GrassBagGlassCircleButton), findsNWidgets(2));
    expect(find.text('src/features/timer/SessionCard.tsx'), findsOneWidget);
    expect(find.byTooltip('返回'), findsOneWidget);
    expect(find.byTooltip('查看完整文件'), findsOneWidget);

    await tester.tap(find.byTooltip('查看完整文件'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('只看改动'), findsOneWidget);
    expect(find.text('文件内容'), findsOneWidget);

    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.text('parent-route'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'single-hunk diff omits floating pagination capsule and uses single superellipse glass card',
      (tester) async {
    await tester.pumpWidget(_hostPage(
      path: 'app.ts',
      before: 'const a = 1;\nconst b = 2;\n',
      after: 'const a = 1;\nconst b = 3;\n',
    ));
    await tester.pumpAndSettle();

    expect(find.byTooltip('上一处'), findsNothing);
    expect(find.byTooltip('下一处'), findsNothing);

    final surfaces = tester
        .widgetList<GrassBagFresnelGlassSurface>(
          find.byType(GrassBagFresnelGlassSurface),
        )
        .toList();
    expect(surfaces, hasLength(1));
    final hunkCard = surfaces.single;
    expect(hunkCard.isPill, isFalse);
    expect(hunkCard.paintTopSheen, isFalse);
    expect(hunkCard.elevated, isFalse);
    expect(hunkCard.clipBehavior, Clip.antiAlias);
    expect(hunkCard.borderRadius, 20);

    // No nested glass-on-glass surface inside the diff card.
    expect(
      find.descendant(
        of: find.byType(GrassBagFresnelGlassSurface).first,
        matching: find.byType(GrassBagFresnelGlassSurface),
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'multi-hunk diff renders floating pill pagination capsule with spring tap controls',
      (tester) async {
    final (before, after) = _multiHunkSample();
    await tester.pumpWidget(_hostPage(
      path: 'src/timer.ts',
      before: before,
      after: after,
    ));
    await tester.pumpAndSettle();

    final pillFinder = find.byWidgetPredicate(
      (w) => w is GrassBagFresnelGlassSurface && w.isPill,
    );
    expect(pillFinder, findsOneWidget);
    final pill = tester.widget<GrassBagFresnelGlassSurface>(pillFinder);
    expect(pill.elevated, isTrue);
    expect(pill.paintTopSheen, isFalse);

    expect(
      find.descendant(of: pillFinder, matching: find.byType(GrassBagSpringTap)),
      findsNWidgets(2),
    );
    expect(
      find.descendant(
        of: pillFinder,
        matching: find.byType(GrassBagFresnelGlassSurface),
      ),
      findsNothing,
    );
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is BackdropFilter &&
            w.filter ==
                ImageFilter.blur(
                  sigmaX: 20,
                  sigmaY: 20,
                  tileMode: TileMode.clamp,
                ),
      ),
      findsOneWidget,
    );
    expect(find.text('第 1 / 2 处'), findsOneWidget);

    final prevSpring = tester.widget<GrassBagSpringTap>(
      find.descendant(
        of: find.byTooltip('上一处'),
        matching: find.byType(GrassBagSpringTap),
      ),
    );
    final nextSpring = tester.widget<GrassBagSpringTap>(
      find.descendant(
        of: find.byTooltip('下一处'),
        matching: find.byType(GrassBagSpringTap),
      ),
    );
    expect(prevSpring.enabled, isFalse);
    expect(nextSpring.enabled, isTrue);

    await tester.tap(find.byTooltip('下一处'));
    await tester.pumpAndSettle();
    expect(find.text('第 2 / 2 处'), findsOneWidget);
    expect(
      tester
          .widget<GrassBagSpringTap>(
            find.descendant(
              of: find.byTooltip('下一处'),
              matching: find.byType(GrassBagSpringTap),
            ),
          )
          .enabled,
      isFalse,
    );

    await tester.tap(find.byTooltip('上一处'));
    await tester.pumpAndSettle();
    expect(find.text('第 1 / 2 处'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'full-source view uses separate non-nested GrassBagFresnelGlassSurface cards',
      (tester) async {
    final (before, after) = _multiHunkSample();
    await tester.pumpWidget(_hostPage(
      path: 'src/timer.ts',
      before: before,
      after: after,
      brightness: Brightness.dark,
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('查看完整文件'));
    await tester.pumpAndSettle();

    expect(find.text('原版'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('新版'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('新版'), findsOneWidget);
    final cards = tester
        .widgetList<GrassBagFresnelGlassSurface>(
          find.byType(GrassBagFresnelGlassSurface),
        )
        .where((w) => !w.isPill)
        .toList();
    expect(cards, isNotEmpty);
    for (final card in cards) {
      expect(card.borderRadius, 20);
      expect(card.paintTopSheen, isFalse);
      expect(card.clipBehavior, Clip.antiAlias);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'renders cleanly across liquid, frosted, solid, highContrast, and reduceTransparency fallback modes',
      (tester) async {
    final (before, after) = _multiHunkSample();
    for (final brightness in [Brightness.light, Brightness.dark]) {
      for (final tier in [
        GrassBagGlassTier.liquid,
        GrassBagGlassTier.frosted,
        GrassBagGlassTier.solid,
      ]) {
        await tester.pumpWidget(_hostPage(
          path: 'src/mode.ts',
          before: before,
          after: after,
          brightness: brightness,
          tier: tier,
        ));
        await tester.pumpAndSettle();
        expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
        expect(find.text('第 1 / 2 处'), findsOneWidget);
        if (tier == GrassBagGlassTier.solid) {
          expect(find.byType(BackdropFilter), findsNothing);
        } else {
          final expectedSigma = tier == GrassBagGlassTier.liquid ? 20.0 : 14.0;
          expect(
            find.byWidgetPredicate(
              (w) =>
                  w is BackdropFilter &&
                  w.filter ==
                      ImageFilter.blur(
                        sigmaX: expectedSigma,
                        sigmaY: expectedSigma,
                        tileMode: TileMode.clamp,
                      ),
            ),
            findsOneWidget,
          );
        }
        expect(tester.takeException(), isNull);
      }
    }

    // Reduce transparency alone degrades surfaces to solid opaque superellipses
    await tester.pumpWidget(_hostPage(
      path: 'src/reduced.ts',
      before: before,
      after: after,
      brightness: Brightness.dark,
      tier: GrassBagGlassTier.liquid,
      reduceTransparency: true,
    ));
    await tester.pumpAndSettle();
    final reducedCardDecorated = tester.widget<DecoratedBox>(
      find
          .descendant(
            of: find.byWidgetPredicate(
              (w) => w is GrassBagFresnelGlassSurface && !w.isPill,
            ),
            matching: find.byType(DecoratedBox),
          )
          .first,
    );
    final reducedColor =
        (reducedCardDecorated.decoration as ShapeDecoration).color!;
    expect(reducedColor.a, 1.0);
    expect(find.byType(BackdropFilter), findsNothing);
    expect(tester.takeException(), isNull);

    // High contrast + reduce transparency degrade surfaces to solid opaque superellipses
    await tester.pumpWidget(_hostPage(
      path: 'src/accessible.ts',
      before: before,
      after: after,
      brightness: Brightness.dark,
      tier: GrassBagGlassTier.liquid,
      highContrast: true,
      reduceTransparency: true,
    ));
    await tester.pumpAndSettle();

    final pillDecorated = tester.widget<DecoratedBox>(
      find
          .descendant(
            of: find.byWidgetPredicate(
              (w) => w is GrassBagFresnelGlassSurface && w.isPill,
            ),
            matching: find.byType(DecoratedBox),
          )
          .first,
    );
    final shape = (pillDecorated.decoration as ShapeDecoration).shape;
    expect(shape, isA<StadiumBorder>());
    expect((shape as StadiumBorder).side.width, greaterThanOrEqualTo(1.0));

    final cardDecorated = tester.widget<DecoratedBox>(
      find
          .descendant(
            of: find.byWidgetPredicate(
              (w) => w is GrassBagFresnelGlassSurface && !w.isPill,
            ),
            matching: find.byType(DecoratedBox),
          )
          .first,
    );
    final cardShape = (cardDecorated.decoration as ShapeDecoration).shape;
    expect(cardShape, isA<RoundedSuperellipseBorder>());
    expect(
      (cardShape as RoundedSuperellipseBorder).side.width,
      greaterThanOrEqualTo(1.0),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'preserves read-only semantics and character-level highlight on 1:1 replacements',
      (tester) async {
    await tester.pumpWidget(_hostPage(
      path: 'src/copy.ts',
      before: 'const title = "old";\n',
      after: 'const title = "new";\n',
    ));
    await tester.pumpAndSettle();

    expect(find.text('修改文件  ·  只读，尚未保存'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'原版 第1行')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'新版 第1行')), findsOneWidget);
    expect(find.textContaining('old', findRichText: true), findsWidgets);
    expect(find.textContaining('new', findRichText: true), findsWidgets);

    final richTexts = tester.widgetList<SelectableText>(
      find.byType(SelectableText),
    );
    final highlighted = richTexts.any((st) {
      final span = st.textSpan;
      if (span == null || span.children == null) return false;
      return span.children!.any(
        (child) =>
            child is TextSpan &&
            child.style?.fontWeight == FontWeight.bold &&
            child.style?.backgroundColor != null,
      );
    });
    expect(highlighted, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow 320pt layout with 1.8x text scale has zero overflow',
      (tester) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final (before, after) = _multiHunkSample();
    await tester.pumpWidget(_hostPage(
      path: 'src/very/deep/folder/name/ComponentWithLongName.tsx',
      before: before,
      after: after,
      brightness: Brightness.dark,
      textScale: 1.8,
    ));
    await tester.pumpAndSettle();

    expect(find.text('第 1 / 2 处'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unchanged file hides toggle button and opens source mode cleanly',
      (tester) async {
    await tester.pumpWidget(_hostPage(
      path: 'README.md',
      before: 'hello',
      after: 'hello',
    ));
    await tester.pumpAndSettle();

    expect(find.byTooltip('查看完整文件'), findsNothing);
    expect(find.byTooltip('只看改动'), findsNothing);
    expect(find.text('文件内容'), findsOneWidget);
    expect(find.byType(GrassBagGlassCircleButton), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('scroll top clearance keeps content below floating header',
      (tester) async {
    final (before, after) = _multiHunkSample();
    await tester.pumpWidget(_hostPage(
      path: 'src/scroll.ts',
      before: before,
      after: after,
    ));
    await tester.pumpAndSettle();

    final headerBottom =
        tester.getBottomLeft(find.byType(GrassBagUnifiedHeader)).dy;
    final headingTop = tester.getTopLeft(find.text('逐行对比')).dy;
    expect(headingTop, greaterThanOrEqualTo(headerBottom));
    expect(find.byIcon(CupertinoIcons.chevron_back), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
