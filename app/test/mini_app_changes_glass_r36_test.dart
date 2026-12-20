import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/mini_app_changes_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityScope;

const String _captureStage = String.fromEnvironment('MINIAPP_CHANGES_R36_STAGE');
const String _captureOutDir = String.fromEnvironment('MINIAPP_CHANGES_R36_OUT');

/// Realistic multi-hunk TypeScript/mini-app diff fixture whose first hunk fills
/// an entire 390x844 viewport so red/green diff rows refract directly beneath
/// both the floating GrassBagUnifiedHeader and the floating pagination capsule.
(String before, String after) _richMultiHunkDiff() {
  final beforeLines = <String>[
    'import { GlassSurface, resolveTier } from "@grassbag/ui";',
    'import { useThemeTokens } from "../theme/tokens";',
    'export function buildCapsuleStyle(opts: CardStyleOptions) {',
    '  const tokens = useThemeTokens();',
    '  const solid = opts.tier === "solid";',
    '  const sigma = opts.tier === "liquid" ? 20 : 14;',
    '  const alpha = solid ? 1.0 : 0.78;',
    '  const tint = solid ? tokens.cardSolid : "rgba(255,255,255,0.78)";',
    '  const shadow = "0 6px 20px rgba(0, 0, 0, 0.24)";',
    '  const clip = "rrect(999px)";',
    '  const borderWidth = 0.5;',
    '  const borderColor = tokens.sep;',
    '  return {',
    '    background: tint,',
    '    backdropFilter: solid ? "none" : "blur(20px)",',
    '    boxShadow: shadow,',
    '    clipPath: clip,',
    '    borderWidth,',
    '    borderColor,',
    '    borderRadius: 999,',
    '    paddingInline: 6,',
    '    paddingBlock: 6,',
    '    elevated: true,',
    '  };',
    '}',
    '// ---- 间隔上下文 1 ----',
    'export const MAX_DIFF_WIDTH = 820;',
    'export const DEFAULT_CARD_RADIUS = 20;',
    'export const CODE_FONT_SIZE = 13;',
    'export const LINE_NUMBER_SCALE = 4.5;',
    'export const HEADER_MIN_HIT = 44;',
    'export function badgeTone(isOld: boolean) {',
    '  return isOld ? "errSoft" : "okSoft";',
    '}',
    '// ---- 间隔上下文 2 ----',
    'export const FOOTER_SAFE_OFFSET = 14;',
    'export const SCROLL_MIST_PROGRESS = 0.88;',
    'export const HUNK_CONTEXT_LINES = 2;',
    'export const MAX_SOURCE_PAGE_LINES = 512;',
    'export const READ_ONLY_REVIEW = true;',
    'export function shouldShowPagination(total: number) {',
    '  return total > 1;',
    '}',
  ];

  final afterLines = <String>[
    'import { GlassSurface, resolveTier } from "@grassbag/ui";',
    'import { useThemeTokens } from "../theme/tokens";',
    'export function buildCapsuleStyle(opts: CardStyleOptions) {',
    '  const tokens = useThemeTokens();',
    '  const highContrast = Boolean(opts.highContrast);',
    '  const effectiveSolid = opts.tier === "solid" || highContrast;',
    '  const isLiquid = opts.tier === "liquid" && !effectiveSolid;',
    '  const sigma = isLiquid ? 20 : 14;',
    '  const alpha = isLiquid ? 0.62 : 0.84;',
    r'  const tint = effectiveSolid ? tokens.cardSolid : `alpha:${alpha}`;',
    '  const shadow = opts.isDark || effectiveSolid ? "none" : "subtle";',
    '  const clip = "stadium()";',
    '  const borderWidth = highContrast ? 1.1 : effectiveSolid ? 0.65 : 0.5;',
    '  const borderColor = highContrast ? tokens.sepStrong : tokens.sep;',
    '  return {',
    '    background: tint,',
    '    backdropFilter: effectiveSolid ? "none" : "blur(clamp)",',
    '    boxShadow: shadow,',
    '    clipPath: clip,',
    '    borderWidth,',
    '    borderColor,',
    '    borderRadius: 999,',
    '    paddingInline: 6,',
    '    paddingBlock: 6,',
    '    elevated: !opts.isDark && !effectiveSolid,',
    '    highContrast,',
    '  };',
    '}',
    '// ---- 间隔上下文 1 ----',
    'export const MAX_DIFF_WIDTH = 820;',
    'export const DEFAULT_CARD_RADIUS = 20;',
    'export const CODE_FONT_SIZE = 13;',
    'export const LINE_NUMBER_SCALE = 4.5;',
    'export const HEADER_MIN_HIT = 44;',
    'export function badgeTone(isOld: boolean, highContrast = false) {',
    '  const outline = highContrast ? (isOld ? "err" : "ok") : "none";',
    '  return { token: isOld ? "errSoft" : "okSoft", outline };',
    '}',
    '// ---- 间隔上下文 2 ----',
    'export const FOOTER_SAFE_OFFSET = 14;',
    'export const SCROLL_MIST_PROGRESS = 0.88;',
    'export const HUNK_CONTEXT_LINES = 2;',
    'export const MAX_SOURCE_PAGE_LINES = 512;',
    'export const READ_ONLY_REVIEW = true;',
    'export function shouldShowPagination(total: number) {',
    '  return total > 1 && READ_ONLY_REVIEW;',
    '}',
  ];

  return (beforeLines.join('\n'), afterLines.join('\n'));
}

Future<void> _loadCaptureFonts() async {
  final cupertinoCandidates = [
    'build/unit_test_assets/packages/cupertino_icons/assets/CupertinoIcons.ttf',
    '${Platform.environment['HOME']}/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf',
  ];
  for (final p in cupertinoCandidates) {
    final f = File(p);
    if (f.existsSync()) {
      final loader = FontLoader('packages/cupertino_icons/CupertinoIcons');
      loader.addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
      break;
    }
  }
  const cjkCandidates = [
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ];
  for (final p in cjkCandidates) {
    final f = File(p);
    if (f.existsSync()) {
      final bytes = f.readAsBytesSync();
      for (final fam in [
        'SF Pro Display',
        'SF Pro Text',
        '.AppleSystemUIFont',
        'PingFang SC',
        'Hiragino Sans GB',
        'Noto Sans CJK SC',
        'Roboto',
        'sans-serif',
        'FlutterTest',
        'Ahem',
      ]) {
        final loader = FontLoader(fam);
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
        await loader.load();
      }
      break;
    }
  }
  const monoCandidates = [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Menlo.ttc',
  ];
  for (final p in monoCandidates) {
    final f = File(p);
    if (f.existsSync()) {
      final loader = FontLoader('monospace');
      loader.addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
      break;
    }
  }
}

Future<void> _saveRepaintPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String path,
) async {
  final boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final bytes = await tester.runAsync(() async {
    final img = await boundary.toImage(pixelRatio: 2.0);
    try {
      final bd = await img.toByteData(format: ui.ImageByteFormat.png);
      return bd!.buffer.asUint8List();
    } finally {
      img.dispose();
    }
  });
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes!);
}

Widget _hostPage({
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  bool reduceTransparency = false,
  double devicePixelRatio = 1.0,
  GlobalKey? captureKey,
}) {
  final (before, after) = _richMultiHunkDiff();
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  final page = MiniAppChangesPage(
    path: 'src/components/PaginationCapsule.tsx',
    before: before,
    after: after,
  );
  final child = captureKey != null
      ? RepaintBoundary(key: captureKey, child: page)
      : page;

  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: tokens.toMaterialTheme(),
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(390, 844),
        devicePixelRatio: devicePixelRatio,
        padding: const EdgeInsets.only(top: 47, bottom: 34),
        viewPadding: const EdgeInsets.only(top: 47, bottom: 34),
        highContrast: highContrast,
      ),
      child: GlassAccessibilityScope(
        reduceTransparency: reduceTransparency,
        reduceMotion: false,
        child: GrassBagGlassTierScope(
          tier: tier,
          child: child,
        ),
      ),
    ),
  );
}

GrassBagFresnelGlassSurface _pillSurface(WidgetTester tester) =>
    tester.widget<GrassBagFresnelGlassSurface>(
      find.byWidgetPredicate(
        (w) => w is GrassBagFresnelGlassSurface && w.isPill,
      ),
    );

List<GrassBagFresnelGlassSurface> _cardSurfaces(WidgetTester tester) => tester
    .widgetList<GrassBagFresnelGlassSurface>(
      find.byWidgetPredicate(
        (w) => w is GrassBagFresnelGlassSurface && !w.isPill,
      ),
    )
    .toList();

DecoratedBox _firstDecoratedBoxIn(WidgetTester tester, Finder ancestor) =>
    tester.widget<DecoratedBox>(
      find.descendant(of: ancestor, matching: find.byType(DecoratedBox)).first,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    if (_captureStage.isNotEmpty && _captureOutDir.isNotEmpty) {
      await _loadCaptureFonts();
    }
  });

  group('R36-B2 MiniAppChangesPage three-tier glass & accessibility', () {
    testWidgets(
      'distinguishes liquid (sigma 20, clearer) vs frosted (sigma 14, denser) and removes dark dirty shadows',
      (tester) async {
        for (final brightness in [Brightness.light, Brightness.dark]) {
          final isDark = brightness == Brightness.dark;

          // Liquid tier
          await tester.pumpWidget(
            _hostPage(brightness: brightness, tier: GrassBagGlassTier.liquid),
          );
          await tester.pumpAndSettle();

          final liquidPill = _pillSurface(tester);
          expect(liquidPill.paintTopSheen, isFalse);
          expect(
            liquidPill.elevated,
            isDark ? isFalse : isTrue,
            reason: isDark
                ? 'Dark liquid capsule must not carry elevated dirty shadow'
                : 'Light liquid capsule keeps subtle ambient elevation',
          );
          final liquidAlpha = liquidPill.tintColor!.a;
          expect(liquidAlpha, lessThan(0.70));

          final pillFinder = find.byWidgetPredicate(
            (w) => w is GrassBagFresnelGlassSurface && w.isPill,
          );
          final pillStack = find
              .ancestor(of: pillFinder, matching: find.byType(Stack))
              .first;
          final liquidBackdropFinder = find.descendant(
            of: pillStack,
            matching: find.byType(BackdropFilter),
          );
          final liquidBackdrop = tester.widget<BackdropFilter>(
            liquidBackdropFinder,
          );
          expect(
            liquidBackdrop.filter,
            equals(
              ui.ImageFilter.blur(
                sigmaX: 20,
                sigmaY: 20,
                tileMode: ui.TileMode.clamp,
              ),
            ),
          );

          // Clipped cleanly with StadiumBorder / ClipPath (no RRect mismatch).
          expect(
            find.ancestor(
              of: liquidBackdropFinder,
              matching: find.byWidgetPredicate(
                (w) =>
                    w is ClipPath &&
                    w.clipper is ShapeBorderClipper &&
                    (w.clipper as ShapeBorderClipper).shape is StadiumBorder,
              ),
            ),
            findsOneWidget,
          );

          // Verify zero BoxShadow rendered inside dark liquid pill.
          if (isDark) {
            final decBoxes = tester.widgetList<DecoratedBox>(
              find.descendant(
                of: pillFinder,
                matching: find.byType(DecoratedBox),
              ),
            );
            for (final db in decBoxes) {
              if (db.decoration is ShapeDecoration) {
                expect((db.decoration as ShapeDecoration).shadows, isNull);
              }
            }
          }

          // Frosted tier
          await tester.pumpWidget(
            _hostPage(brightness: brightness, tier: GrassBagGlassTier.frosted),
          );
          await tester.pumpAndSettle();

          final frostedPill = _pillSurface(tester);
          expect(frostedPill.paintTopSheen, isFalse);
          expect(frostedPill.elevated, isDark ? isFalse : isTrue);
          expect(
            frostedPill.tintColor!.a,
            greaterThan(liquidAlpha + 0.15),
            reason:
                'Frosted pagination capsule must be visibly denser than liquid',
          );
          final frostedPillFinder = find.byWidgetPredicate(
            (w) => w is GrassBagFresnelGlassSurface && w.isPill,
          );
          final frostedStack = find
              .ancestor(of: frostedPillFinder, matching: find.byType(Stack))
              .first;
          final frostedBackdrop = tester.widget<BackdropFilter>(
            find.descendant(
              of: frostedStack,
              matching: find.byType(BackdropFilter),
            ),
          );
          expect(
            frostedBackdrop.filter,
            equals(
              ui.ImageFilter.blur(
                sigmaX: 14,
                sigmaY: 14,
                tileMode: ui.TileMode.clamp,
              ),
            ),
          );
          expect(tester.takeException(), isNull);
        }
      },
    );

    for (final brightness in [Brightness.light, Brightness.dark]) {
      final modeLabel = brightness == Brightness.dark ? 'dark' : 'light';

      testWidgets(
        'solid tier ($modeLabel) uses zero BackdropFilter, pure t.cardSolid, t.sep border, and zero shadows',
        (tester) async {
          final tokens = GrassBagTokens.resolve(
            GrassBagAccent.teal,
            brightness,
          );
          await tester.pumpWidget(
            _hostPage(brightness: brightness, tier: GrassBagGlassTier.solid),
          );
          await tester.pumpAndSettle();

          expect(find.byType(BackdropFilter), findsNothing);
          expect(find.text('第 1 / 4 处'), findsOneWidget);

          final pillFinder = find.byWidgetPredicate(
            (w) => w is GrassBagFresnelGlassSurface && w.isPill,
          );
          final pill = _pillSurface(tester);
          expect(pill.elevated, isFalse);
          expect(pill.tintColor, equals(tokens.cardSolid));
          final pillDec =
              _firstDecoratedBoxIn(tester, pillFinder).decoration
                  as ShapeDecoration;
          expect(pillDec.color, equals(tokens.cardSolid));
          expect(pillDec.shadows, isNull);
          expect((pillDec.shape as StadiumBorder).side.color, equals(tokens.sep));

          final cardFinder = find.byWidgetPredicate(
            (w) => w is GrassBagFresnelGlassSurface && !w.isPill,
          );
          final card = _cardSurfaces(tester).single;
          expect(card.elevated, isFalse);
          expect(card.tintColor, equals(tokens.cardSolid));
          final cardDec =
              _firstDecoratedBoxIn(tester, cardFinder).decoration
                  as ShapeDecoration;
          expect(cardDec.color, equals(tokens.cardSolid));
          expect(cardDec.shadows, isNull);
          expect(
            (cardDec.shape as RoundedSuperellipseBorder).side.color,
            equals(tokens.sep),
          );
          expect(tester.takeException(), isNull);
        },
      );

      testWidgets(
        'highContrast ($modeLabel) forces solid zero-blur t.cardSolid, >=1.0px t.sepStrong borders, and semantic badge outlines',
        (tester) async {
          final tokens = GrassBagTokens.resolve(
            GrassBagAccent.teal,
            brightness,
            highContrast: true,
          );
          await tester.pumpWidget(
            _hostPage(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              highContrast: true,
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byType(BackdropFilter), findsNothing);

          final pillFinder = find.byWidgetPredicate(
            (w) => w is GrassBagFresnelGlassSurface && w.isPill,
          );
          final pill = _pillSurface(tester);
          expect(pill.elevated, isFalse);
          expect(pill.tintColor, equals(tokens.cardSolid));
          final pillDec =
              _firstDecoratedBoxIn(tester, pillFinder).decoration
                  as ShapeDecoration;
          expect(pillDec.color, equals(tokens.cardSolid));
          expect(pillDec.shadows, isNull);
          final pillSide = (pillDec.shape as StadiumBorder).side;
          expect(pillSide.width, greaterThanOrEqualTo(1.0));
          expect(pillSide.color, equals(tokens.sepStrong));

          final cardFinder = find.byWidgetPredicate(
            (w) => w is GrassBagFresnelGlassSurface && !w.isPill,
          );
          final cardDec =
              _firstDecoratedBoxIn(tester, cardFinder).decoration
                  as ShapeDecoration;
          expect(cardDec.color, equals(tokens.cardSolid));
          expect(cardDec.shadows, isNull);
          final cardSide = (cardDec.shape as RoundedSuperellipseBorder).side;
          expect(cardSide.width, greaterThanOrEqualTo(1.0));
          expect(cardSide.color, equals(tokens.sepStrong));

          // Semantic high-contrast borders on − 移除 / + 新增 badges.
          final removedBadgeDec =
              tester
                      .widget<DecoratedBox>(
                        find.ancestor(
                          of: find.textContaining('− 移除'),
                          matching: find.byType(DecoratedBox),
                        ).first,
                      )
                      .decoration
                  as ShapeDecoration;
          final removedSide = (removedBadgeDec.shape as StadiumBorder).side;
          expect(removedSide.width, greaterThanOrEqualTo(1.0));
          expect(removedSide.color.toARGB32(), equals(tokens.err.withValues(alpha: removedSide.color.a).toARGB32()));
          expect(removedSide.color.a, greaterThanOrEqualTo(0.70));

          final addedBadgeDec =
              tester
                      .widget<DecoratedBox>(
                        find.ancestor(
                          of: find.textContaining('+ 新增'),
                          matching: find.byType(DecoratedBox),
                        ).first,
                      )
                      .decoration
                  as ShapeDecoration;
          final addedSide = (addedBadgeDec.shape as StadiumBorder).side;
          expect(addedSide.width, greaterThanOrEqualTo(1.0));
          expect(addedSide.color.toARGB32(), equals(tokens.ok.withValues(alpha: addedSide.color.a).toARGB32()));
          expect(addedSide.color.a, greaterThanOrEqualTo(0.70));

          // Switch to source view and verify source cards + 原版/新版 badges.
          await tester.tap(find.byTooltip('查看完整文件'));
          await tester.pumpAndSettle();
          expect(find.byType(BackdropFilter), findsNothing);
          final srcCards = _cardSurfaces(tester);
          expect(srcCards, isNotEmpty);
          for (final sc in srcCards) {
            expect(sc.tintColor, equals(tokens.cardSolid));
          }
          final origBadgeDec =
              tester
                      .widget<DecoratedBox>(
                        find.ancestor(
                          of: find.text('原版'),
                          matching: find.byType(DecoratedBox),
                        ).first,
                      )
                      .decoration
                  as ShapeDecoration;
          expect((origBadgeDec.shape as StadiumBorder).side.width, greaterThanOrEqualTo(1.0));
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets(
      'reduceTransparency degrades liquid mode to opaque zero-blur cardSolid surface',
      (tester) async {
        final tokens = GrassBagTokens.resolve(
          GrassBagAccent.teal,
          Brightness.dark,
        );
        await tester.pumpWidget(
          _hostPage(
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            reduceTransparency: true,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(BackdropFilter), findsNothing);
        final pill = _pillSurface(tester);
        expect(pill.elevated, isFalse);
        expect(pill.tintColor, equals(tokens.cardSolid));
        expect(tester.takeException(), isNull);
      },
    );
  });

  if (_captureStage.isNotEmpty && _captureOutDir.isNotEmpty) {
    final specs = [
      (name: 'light_liquid', b: Brightness.light, tier: GrassBagGlassTier.liquid, hc: false),
      (name: 'light_frosted', b: Brightness.light, tier: GrassBagGlassTier.frosted, hc: false),
      (name: 'light_solid', b: Brightness.light, tier: GrassBagGlassTier.solid, hc: false),
      (name: 'light_hc', b: Brightness.light, tier: GrassBagGlassTier.liquid, hc: true),
      (name: 'dark_liquid', b: Brightness.dark, tier: GrassBagGlassTier.liquid, hc: false),
      (name: 'dark_frosted', b: Brightness.dark, tier: GrassBagGlassTier.frosted, hc: false),
      (name: 'dark_solid', b: Brightness.dark, tier: GrassBagGlassTier.solid, hc: false),
      (name: 'dark_hc', b: Brightness.dark, tier: GrassBagGlassTier.liquid, hc: true),
    ];

    for (final spec in specs) {
      testWidgets('capture $_captureStage ${spec.name}', (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        tester.view.physicalSize = const Size(390 * 2, 844 * 2);
        tester.view.devicePixelRatio = 2.0;
        try {
          final key = GlobalKey();
          await tester.pumpWidget(
            _hostPage(
              brightness: spec.b,
              tier: spec.tier,
              highContrast: spec.hc,
              devicePixelRatio: 2.0,
              captureKey: key,
            ),
          );
          await tester.pumpAndSettle();

          // Scroll so colored diff lines pass directly underneath both
          // the floating header and the floating pagination capsule.
          await tester.drag(find.byType(ListView), const Offset(0, -340));
          await tester.pumpAndSettle();

          await _saveRepaintPng(
            tester,
            key,
            '$_captureOutDir/${_captureStage}_${spec.name}.png',
          );
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }
  }
}
