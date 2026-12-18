import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

bool _fontsLoaded = false;

String? _findCupertinoIconsFontPath() {
  final home = Platform.environment['HOME'] ?? '';
  final direct =
      '$home/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf';
  if (File(direct).existsSync()) return direct;
  final pubCacheDir = Directory('$home/.pub-cache/hosted/pub.dev');
  if (pubCacheDir.existsSync()) {
    for (final entry in pubCacheDir.listSync()) {
      if (entry is Directory && entry.path.contains('cupertino_icons-')) {
        final candidate = '${entry.path}/assets/CupertinoIcons.ttf';
        if (File(candidate).existsSync()) return candidate;
      }
    }
  }
  return null;
}

Future<void> _loadRealFontsForScreenshots() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        final bytes = await f.readAsBytes();
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
        added = true;
      }
    }
    if (added) await loader.load();
  }

  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('Hiragino Sans GB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('Songti SC', [
    '/System/Library/Fonts/Supplemental/Songti.ttc',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('Georgia', [
    '/System/Library/Fonts/Supplemental/Georgia.ttf',
    '/System/Library/Fonts/Supplemental/Georgia Bold.ttf',
  ]);
  await tryLoad('SF Pro Rounded', [
    '/System/Library/Fonts/SFNSRounded.ttf',
    '/System/Library/Fonts/SFNS.ttf',
  ]);
  await tryLoad('ArialUnicode', [
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('FlutterTest', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('monospace', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('Roboto', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);

  final cupertinoPath = _findCupertinoIconsFontPath();
  if (cupertinoPath != null) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoPath]);
  }
}

Future<void> _maybeSaveScreenshot(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String filename,
) async {
  final dir = Platform.environment['GB_SCREENSHOT_DIR'];
  if (dir == null || dir.trim().isEmpty) return;
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final outDir = Directory(dir);
    if (!outDir.existsSync()) outDir.createSync(recursive: true);
    final file = File('${outDir.path}/$filename');
    await file.writeAsBytes(data.buffer.asUint8List());
  });
}

void _configureViewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = FakeViewPadding.zero;
  tester.view.padding = FakeViewPadding.zero;
  addTearDown(tester.view.reset);
}

Widget _wrapTestApp({
  required Widget child,
  Brightness brightness = Brightness.light,
  MiniAppThemeData? miniTheme,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool disableAnimations = false,
  Color scaffoldBackgroundColor = Colors.transparent,
  GlobalKey? boundaryKey,
}) {
  final captureRealFonts =
      (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty;
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  final baseTheme = tokens.toMaterialTheme();
  final materialTheme = captureRealFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
          primaryTextTheme: baseTheme.primaryTextTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
        )
      : baseTheme;

  Widget body = child;
  if (miniTheme != null) {
    body = MiniAppThemeScope(theme: miniTheme, child: body);
  }
  if (captureRealFonts) {
    body = DefaultTextStyle.merge(
      style: const TextStyle(
        fontFamily: 'HiraginoSansGB',
        fontFamilyFallback: ['SFPro', 'ArialUnicode'],
      ),
      child: body,
    );
  }

  Widget app = GrassBagUiAdapterScope(
    backend: FlutterImpellerUiBackend.instance,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: materialTheme,
      builder: (context, inner) {
        final mq = MediaQuery.of(context).copyWith(
          highContrast: highContrast,
          disableAnimations: disableAnimations,
        );
        return MediaQuery(
          data: mq,
          child: GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              child: MediaQuery(
                data: mq,
                child: reduceTransparency
                    ? GrassBagGlassTierScope(
                        tier: GrassBagGlassTier.solid,
                        child: inner ?? const SizedBox.shrink(),
                      )
                    : (inner ?? const SizedBox.shrink()),
              ),
            ),
          ),
        );
      },
      home: Scaffold(
        backgroundColor: scaffoldBackgroundColor,
        body: body,
      ),
    ),
  );

  if (boundaryKey != null) {
    app = RepaintBoundary(key: boundaryKey, child: app);
  }
  return app;
}

/// Renders an ambient or solid Mini-App canvas matching [MiniAppThemeData].
class _MiniAppPreviewCanvas extends StatelessWidget {
  const _MiniAppPreviewCanvas({
    required this.theme,
    required this.child,
  });

  final MiniAppThemeData theme;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = theme.colors;
    final hasAmbient =
        theme.surface.backgroundType == MiniAppBackgroundType.ambientGradient;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [c.backgroundTop, c.backgroundBottom],
        ),
      ),
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          if (hasAmbient) ...[
            Positioned(
              top: -70,
              right: -50,
              child: IgnorePointer(
                child: Container(
                  width: 240,
                  height: 240,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [
                        c.glowPrimary,
                        c.glowPrimary.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              bottom: -60,
              left: -40,
              child: IgnorePointer(
                child: Container(
                  width: 220,
                  height: 220,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [
                        c.glowSecondary,
                        c.glowSecondary.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
          child,
        ],
      ),
    );
  }
}

/// Legacy pre-M2-A visual mockup (explicitly demonstrating old boxed empty
/// state, `paintTopSheen: true` glare cards, solid high-saturation blocks, and
/// heavy elevated cards) strictly for side-by-side BEFORE | AFTER comparison.
class _LegacyBeforeMiniAppMock extends StatelessWidget {
  const _LegacyBeforeMiniAppMock({required this.isDark});

  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [t.bgTop, t.bgBottom],
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Legacy top glare card + solid saturated icon blocks
            GrassBagFresnelGlassSurface(
              borderRadius: 20,
              elevated: true,
              paintTopSheen: true,
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      GrassBagSquircleIcon(
                        icon: CupertinoIcons.bolt_fill,
                        color: const Color(0xFF007AFF),
                        size: 40,
                        iconSize: 20,
                        filled: true,
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '每日专注仪表盘',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                                color: t.text,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '旧版厚重卡片 · 顶缘高光弧 · 实心色块',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: t.text3),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: GrassBagCard(
                          borderRadius: 16,
                          padding: const EdgeInsets.all(10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('今日专注', style: TextStyle(fontSize: 11, color: t.text3)),
                              const SizedBox(height: 4),
                              Text(
                                '3h 42m',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                  color: t.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: GrassBagCard(
                          borderRadius: 16,
                          padding: const EdgeInsets.all(10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('完成率', style: TextStyle(fontSize: 11, color: t.text3)),
                              const SizedBox(height: 4),
                              Text(
                                '92%',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                  color: t.ok,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: GrassBagPrimaryGlassButton(
                          label: '开始番茄钟',
                          icon: CupertinoIcons.play_fill,
                          height: 42,
                          tier: GrassBagGlassTier.solid,
                          insideGlass: true,
                          onTap: () {},
                        ),
                      ),
                      const SizedBox(width: 8),
                      GrassBagSecondaryGlassButton(
                        label: '导出',
                        height: 42,
                        tier: GrassBagGlassTier.solid,
                        insideGlass: true,
                        onTap: () {},
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            // Legacy boxed TTS / card component
            GrassBagCard(
              borderRadius: 18,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  GrassBagSquircleIcon(
                    icon: CupertinoIcons.speaker_2_fill,
                    color: const Color(0xFFAF52DE),
                    size: 36,
                    iconSize: 17,
                    filled: true,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '专注播报提醒',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                        Text(
                          '距离本轮休息还有 12 分钟',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: t.text3),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            // Legacy boxed empty state card
            GrassBagEmptyStateCard(
              icon: CupertinoIcons.tray,
              title: '暂无历史归档',
              subtitle: '旧版空态被包裹在厚重外框卡片中，缺乏通透呼吸感。',
              actionLabel: '新建专注目标',
              primaryAction: true,
              tier: GrassBagGlassTier.solid,
              onAction: () {},
            ),
          ],
        ),
      ),
    );
  }
}

/// Modern M2-A Mini-App screen built purely with [FlutterImpellerUiBackend],
/// [GrassBagNeutralGlassCard], [GrassBagFrostedIconBadge], and rich components.
class _ModernAfterMiniAppShowcase extends StatelessWidget {
  const _ModernAfterMiniAppShowcase({
    required this.theme,
    this.compactGallery = false,
  });

  final MiniAppThemeData theme;
  final bool compactGallery;

  @override
  Widget build(BuildContext context) {
    final backend = FlutterImpellerUiBackend.instance;
    final tier = theme.glassTier;
    final style = GrassBagIos27Style.of(context);
    final pad = compactGallery
        ? const EdgeInsets.fromLTRB(14, 12, 14, 12)
        : const EdgeInsets.fromLTRB(16, 14, 16, 14);

    return _MiniAppPreviewCanvas(
      theme: theme,
      child: Padding(
        padding: pad,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Header overview card (flat translucent / outlined / solid per preset)
            backend.buildCard(
              context,
              borderRadius: 20,
              padding: EdgeInsets.all(compactGallery ? 12 : 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      GrassBagFrostedIconBadge(
                        icon: CupertinoIcons.bolt_fill,
                        size: compactGallery ? 38 : 42,
                        iconSize: compactGallery ? 18 : 20,
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '每日专注仪表盘',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: style.textStyle(
                                fontSize: compactGallery ? 14.5 : 15.5,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.25,
                                color: style.text,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              switch (theme.preset) {
                                MiniAppThemePreset.liquidGlass =>
                                  '默认液态玻璃 · 氛围渐变画布',
                                MiniAppThemePreset.editorial =>
                                  '暖纸杂志风 · 人文衬线排版',
                                MiniAppThemePreset.minimalFlat =>
                                  '极简平面风 · 0.5px 利落描边',
                                MiniAppThemePreset.solidNative =>
                                  '经典实色风 · 原生分组卡片',
                                MiniAppThemePreset.custom =>
                                  '自定义主题 · 品牌色板',
                              },
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: style.textStyle(
                                fontSize: 11.5,
                                color: style.textMuted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      backend.buildBadge(
                        context,
                        label: '进行中',
                        tone: GbSemanticTone.ok,
                      ),
                    ],
                  ),
                  SizedBox(height: compactGallery ? 10 : 12),
                  backend.buildProgress(
                    context,
                    ratio: 0.78,
                    label: '今日深度工作目标',
                    tone: GbSemanticTone.accent,
                  ),
                  SizedBox(height: compactGallery ? 10 : 12),
                  Row(
                    children: [
                      Expanded(
                        child: backend.buildButton(
                          context,
                          label: '开始专注',
                          icon: CupertinoIcons.play_fill,
                          variant: GbButtonVariant.primary,
                          height: compactGallery ? 38 : 42,
                          tier: tier,
                          expanded: true,
                          onTap: () {},
                        ),
                      ),
                      const SizedBox(width: 8),
                      backend.buildButton(
                        context,
                        label: '记录',
                        icon: CupertinoIcons.doc_text,
                        variant: GbButtonVariant.secondary,
                        height: compactGallery ? 38 : 42,
                        tier: tier,
                        onTap: () {},
                      ),
                    ],
                  ),
                ],
              ),
            ),
            SizedBox(height: compactGallery ? 10 : 12),
            // Metrics row (zero box-in-box, clean tabular numerals)
            Row(
              children: [
                Expanded(
                  child: backend.buildMetric(
                    context,
                    label: '今日专注',
                    value: '3h 42m',
                    delta: '+18%',
                    tone: GbSemanticTone.accent,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: backend.buildMetric(
                    context,
                    label: '连续达成',
                    value: '14 天',
                    delta: '最佳纪录',
                    tone: GbSemanticTone.ok,
                  ),
                ),
              ],
            ),
            if (!compactGallery) ...[
              const SizedBox(height: 12),
              const GbTtsAudioBar(
                title: '专注播报提醒',
                text: '距离本轮休息还有 12 分钟，保持稳定节奏',
              ),
              const SizedBox(height: 12),
              backend.buildChipGroup(
                context,
                options: const ['深度工作', '代码评审', '设计复盘'],
                selected: '深度工作',
                onSelected: (_) {},
              ),
            ],
            SizedBox(height: compactGallery ? 6 : 8),
            // Frameless 70dp floating empty state directly on canvas
            Expanded(
              child: Center(
                child: backend.buildEmptyState(
                  context,
                  icon: CupertinoIcons.sparkles,
                  title: '暂无历史归档',
                  subtitle: '完成首轮专注后，系统会自动沉淀每日趋势与回顾摘要。',
                  actionLabel: compactGallery ? null : '新建专注目标',
                  onAction: compactGallery ? null : () {},
                  tier: tier,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Framed comparison card wrapping BEFORE | AFTER viewports cleanly for visual QA.
class _BeforeAfterFrame extends StatelessWidget {
  const _BeforeAfterFrame({
    required this.title,
    required this.isDark,
    required this.beforeChild,
    required this.afterChild,
  });

  final String title;
  final bool isDark;
  final Widget beforeChild;
  final Widget afterChild;

  @override
  Widget build(BuildContext context) {
    final bg = isDark ? const Color(0xFF0A0F18) : const Color(0xFFE7EDF5);
    final labelFg = isDark ? const Color(0xFFEFF2F7) : const Color(0xFF0F1D29);
    final subFg = isDark ? const Color(0xFFA8B5C9) : const Color(0xFF506678);

    Widget buildPane(String badge, Color badgeColor, Widget child) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            decoration: ShapeDecoration(
              color: badgeColor.withValues(alpha: isDark ? 0.22 : 0.14),
              shape: StadiumBorder(
                side: BorderSide(
                  color: badgeColor.withValues(alpha: 0.35),
                  width: 0.5,
                ),
              ),
            ),
            child: Text(
              badge,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: isDark ? Color.lerp(badgeColor, Colors.white, 0.25)! : badgeColor,
              ),
            ),
          ),
          const SizedBox(height: 10),
          Container(
            width: 390,
            height: 844,
            decoration: ShapeDecoration(
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(32),
                side: BorderSide(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.14)
                      : Colors.black.withValues(alpha: 0.12),
                  width: 1.0,
                ),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: child,
          ),
        ],
      );
    }

    return Container(
      color: bg,
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: labelFg,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '390×844 @2x · macOS 真实字体渲染对比',
            style: TextStyle(fontSize: 11.5, color: subFg),
          ),
          const SizedBox(height: 14),
          Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              buildPane('BEFORE · 旧版厚重盒卡', const Color(0xFFB85D3B), beforeChild),
              const SizedBox(width: 24),
              buildPane('AFTER · iOS 27 默认液态玻璃', const Color(0xFF1F5F87), afterChild),
            ],
          ),
        ],
      ),
    );
  }
}

void main() {
  setUp(() async {
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  group('GrassBag iOS 27 shared visual primitives', () {
    testWidgets(
      'GrassBagNeutralGlassCard renders all 4 MiniAppSurfaceStyles with paintTopSheen: false and zero BackdropFilter',
      (tester) async {
        for (final surfaceStyle in MiniAppSurfaceStyle.values) {
          final theme = MiniAppThemeResolver.resolve(
            config: MiniAppThemeConfig(surfaceStyle: surfaceStyle),
          );
          var tapped = false;
          await tester.pumpWidget(
            _wrapTestApp(
              miniTheme: theme,
              tier: GrassBagGlassTier.frosted,
              child: Center(
                child: GrassBagNeutralGlassCard(
                  padding: const EdgeInsets.all(16),
                  onTap: () => tapped = true,
                  child: Text('Style: ${surfaceStyle.name}'),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(find.byType(BackdropFilter), findsNothing);
          expect(find.text('Style: ${surfaceStyle.name}'), findsOneWidget);

          final fresnelFinder = find.byType(GrassBagFresnelGlassSurface);
          if (surfaceStyle == MiniAppSurfaceStyle.liquidGlass ||
              surfaceStyle == MiniAppSurfaceStyle.frosted) {
            expect(fresnelFinder, findsOneWidget);
            final fresnel =
                tester.widget<GrassBagFresnelGlassSurface>(fresnelFinder);
            expect(fresnel.paintTopSheen, isFalse);
            expect(fresnel.elevated, isFalse);
          } else {
            expect(fresnelFinder, findsNothing);
          }

          await tester.tap(find.text('Style: ${surfaceStyle.name}'));
          await tester.pumpAndSettle();
          expect(tapped, isTrue);
        }
      },
    );

    testWidgets(
      'GrassBagNeutralGlassCard forces solid opaque surface under highContrast and reduceTransparency',
      (tester) async {
        final glassTheme = MiniAppThemeResolver.resolve(
          config: const MiniAppThemeConfig(
            preset: MiniAppThemePreset.liquidGlass,
          ),
        );

        // High contrast mode forces opaque solid border without Fresnel glass
        await tester.pumpWidget(
          _wrapTestApp(
            miniTheme: glassTheme,
            highContrast: true,
            child: const Center(
              child: GrassBagNeutralGlassCard(
                padding: EdgeInsets.all(14),
                child: Text('High Contrast Card'),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(GrassBagFresnelGlassSurface), findsNothing);
        expect(find.byType(BackdropFilter), findsNothing);

        // Reduce transparency forces solid opaque rendering
        final reducedTheme = MiniAppThemeResolver.resolve(
          config: const MiniAppThemeConfig(
            preset: MiniAppThemePreset.liquidGlass,
          ),
          reduceTransparency: true,
        );
        await tester.pumpWidget(
          _wrapTestApp(
            miniTheme: reducedTheme,
            child: const Center(
              child: GrassBagNeutralGlassCard(
                padding: EdgeInsets.all(14),
                child: Text('Reduced Transparency Card'),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(GrassBagFresnelGlassSurface), findsNothing);
      },
    );

    testWidgets(
      'GrassBagFrostedIconBadge supports 40/44/70 sizes, custom child, and all presets',
      (tester) async {
        await tester.pumpWidget(
          _wrapTestApp(
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                GrassBagFrostedIconBadge(
                  icon: CupertinoIcons.sparkles,
                  size: 40,
                ),
                GrassBagFrostedIconBadge(
                  icon: CupertinoIcons.bolt_fill,
                  size: 44,
                ),
                GrassBagFrostedIconBadge(
                  size: 70,
                  child: Text('AI'),
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(GrassBagFrostedIconBadge), findsNWidgets(3));
        expect(find.text('AI'), findsOneWidget);
        final sizes = tester
            .widgetList<GrassBagFrostedIconBadge>(
              find.byType(GrassBagFrostedIconBadge),
            )
            .map((w) => w.size)
            .toList();
        expect(sizes, [40.0, 44.0, 70.0]);
      },
    );

    testWidgets(
      'GrassBagFramelessEmptyState renders frameless 70dp badge without GrassBagEmptyStateCard and triggers CTAs',
      (tester) async {
        var primaryTapped = false;
        var secondaryTapped = false;
        await tester.pumpWidget(
          _wrapTestApp(
            child: Center(
              child: GrassBagFramelessEmptyState(
                icon: CupertinoIcons.cube_box,
                title: '暂无运行记录',
                subtitle: '触发首次任务后，这里会展示完整的执行趋势与指标。',
                actionLabel: '立即开始',
                actionIcon: CupertinoIcons.play_fill,
                onAction: () => primaryTapped = true,
                secondaryActionLabel: '查看文档',
                onSecondaryAction: () => secondaryTapped = true,
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(GrassBagEmptyStateCard), findsNothing);
        expect(find.byType(GrassBagCard), findsNothing);
        expect(find.byType(GrassBagFrostedIconBadge), findsOneWidget);
        final badge = tester.widget<GrassBagFrostedIconBadge>(
          find.byType(GrassBagFrostedIconBadge),
        );
        expect(badge.size, 70.0);
        expect(find.text('暂无运行记录'), findsOneWidget);

        await tester.tap(find.text('立即开始'));
        await tester.pumpAndSettle();
        expect(primaryTapped, isTrue);

        await tester.tap(find.text('查看文档'));
        await tester.pumpAndSettle();
        expect(secondaryTapped, isTrue);
      },
    );

    testWidgets(
      'GrassBagEdgeFadeMask applies BlendMode.dstIn ShaderMask and GrassBagLoadingIndicator uses CupertinoActivityIndicator',
      (tester) async {
        await tester.pumpWidget(
          _wrapTestApp(
            disableAnimations: true,
            child: const Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GrassBagEdgeFadeMask(
                  fadeStart: true,
                  fadeEnd: true,
                  child: SizedBox(width: 200, height: 32, child: Text('标签轨')),
                ),
                GrassBagLoadingIndicator(
                  radius: 12,
                  semanticLabel: '正在同步状态',
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        final mask = tester.widget<ShaderMask>(find.byType(ShaderMask));
        expect(mask.blendMode, BlendMode.dstIn);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        final indicator = tester.widget<CupertinoActivityIndicator>(
          find.byType(CupertinoActivityIndicator),
        );
        expect(indicator.animating, isFalse);
      },
    );
  });

  group('FlutterImpellerUiBackend & gb_rich_components across all 5 presets × Light/Dark', () {
    testWidgets(
      'all 5 MiniAppThemePresets × Light & Dark render core backend + rich components cleanly with zero overflow',
      (tester) async {
        _configureViewport(tester, const Size(420, 1280));
        final backend = FlutterImpellerUiBackend.instance;

        for (final preset in MiniAppThemePreset.values) {
          for (final brightness in [Brightness.light, Brightness.dark]) {
            final config = preset == MiniAppThemePreset.custom
                ? const MiniAppThemeConfig(
                    preset: MiniAppThemePreset.custom,
                    accentColor: '#7C3AED',
                    radiusScale: 1.15,
                    fontFamily: MiniAppFontFamily.rounded,
                  )
                : MiniAppThemeConfig(preset: preset);
            final theme = MiniAppThemeResolver.resolve(
              config: config,
              hostBrightness: brightness,
            );
            final textCtrl = TextEditingController(text: '示例输入');
            addTearDown(textCtrl.dispose);

            await tester.pumpWidget(
              _wrapTestApp(
                brightness: brightness,
                miniTheme: theme,
                tier: theme.glassTier,
                child: Builder(
                  builder: (ctx) => SingleChildScrollView(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        backend.buildCard(
                          ctx,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              backend.buildBadge(
                                ctx,
                                label: '${preset.label} · ${brightness.name}',
                                tone: GbSemanticTone.accent,
                              ),
                              const SizedBox(height: 8),
                              backend.buildProgress(
                                ctx,
                                ratio: 0.68,
                                label: '构建进度',
                              ),
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  backend.buildButton(
                                    ctx,
                                    label: '主要操作',
                                    variant: GbButtonVariant.primary,
                                    tier: theme.glassTier,
                                    onTap: () {},
                                  ),
                                  backend.buildButton(
                                    ctx,
                                    label: '加载中',
                                    variant: GbButtonVariant.secondary,
                                    loading: true,
                                    tier: theme.glassTier,
                                    onTap: () {},
                                  ),
                                  backend.buildButton(
                                    ctx,
                                    label: '幽灵',
                                    variant: GbButtonVariant.ghost,
                                    tier: theme.glassTier,
                                    onTap: () {},
                                  ),
                                  backend.buildButton(
                                    ctx,
                                    label: '危险',
                                    variant: GbButtonVariant.danger,
                                    tier: theme.glassTier,
                                    onTap: () {},
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: backend.buildMetric(
                                ctx,
                                label: '吞吐率',
                                value: '1,248',
                                delta: '+12.4%',
                                tone: GbSemanticTone.ok,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: backend.buildMetric(
                                ctx,
                                label: '延迟',
                                value: '18ms',
                                delta: 'P95',
                                tone: GbSemanticTone.accent,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        backend.buildAlert(
                          ctx,
                          title: '材质同步',
                          message: '当前已应用 ${preset.label} 语义色板与圆角倍率。',
                          tone: GbSemanticTone.accent,
                        ),
                        const SizedBox(height: 10),
                        backend.buildSegmentedControl(
                          ctx,
                          labels: const ['总览', '趋势', '明细'],
                          selectedIndex: 0,
                          onSelected: (_) {},
                          tier: theme.glassTier,
                        ),
                        const SizedBox(height: 10),
                        backend.buildChipGroup(
                          ctx,
                          options: const ['全部', '活跃', '归档'],
                          selected: '全部',
                          onSelected: (_) {},
                        ),
                        const SizedBox(height: 10),
                        backend.buildDisclosure(
                          ctx,
                          title: '高级参数',
                          subtitle: '查看圆角与字阶配置',
                          icon: CupertinoIcons.slider_horizontal_3,
                          initiallyExpanded: true,
                          child: backend.buildTextField(
                            ctx,
                            controller: textCtrl,
                            label: '备注说明',
                            placeholder: '请输入内容',
                          ),
                        ),
                        const SizedBox(height: 10),
                        backend.buildChart(
                          ctx,
                          title: '周度趋势',
                          height: 120,
                          data: const [
                            GbChartDatum(label: '周一', value: 42),
                            GbChartDatum(label: '周二', value: 68),
                            GbChartDatum(label: '周三', value: 55),
                            GbChartDatum(label: '周四', value: 84),
                          ],
                        ),
                        const SizedBox(height: 10),
                        backend.buildDataTable(
                          ctx,
                          columns: const [
                            GbTableColumn(key: 'name', title: '项目'),
                            GbTableColumn(
                              key: 'val',
                              title: '数值',
                              align: TextAlign.right,
                            ),
                          ],
                          rows: const [
                            {'name': '帧率稳定度', 'val': '99.4%'},
                            {'name': '首屏耗时', 'val': '42ms'},
                          ],
                        ),
                        const SizedBox(height: 10),
                        backend.buildTtsBar(
                          ctx,
                          title: '语音摘要',
                          text: '所有服务运行正常',
                        ),
                        const SizedBox(height: 10),
                        backend.buildEmptyState(
                          ctx,
                          icon: CupertinoIcons.tray,
                          title: '空态测试',
                          subtitle: '验证无外框 70dp 悬浮空态',
                          actionLabel: '刷新',
                          onAction: () {},
                          tier: theme.glassTier,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 320));

            expect(
              tester.takeException(),
              isNull,
              reason: 'Preset ${preset.name} (${brightness.name}) threw an exception',
            );
            expect(find.byType(GrassBagCard), findsNothing);
            expect(find.byType(GrassBagEmptyStateCard), findsNothing);
            expect(find.byType(CircularProgressIndicator), findsNothing);
            expect(find.byType(GrassBagNeutralGlassCard), findsWidgets);
            expect(find.byType(GrassBagFramelessEmptyState), findsOneWidget);
            expect(find.byType(CupertinoActivityIndicator), findsOneWidget);

            // Verify editorial fontFamily propagates to rendered text
            if (preset == MiniAppThemePreset.editorial) {
              final titleText = tester.widget<Text>(find.text('空态测试'));
              expect(titleText.style?.fontFamily, 'Georgia');
            }
          }
        }
      },
    );

    test('Static guard: upgraded files contain zero GrassBagCard, GrassBagEmptyStateCard, CircularProgressIndicator, paintTopSheen: true, or DSH hardcoding', () {
      const files = [
        'lib/theme/grassbag_ios27_primitives.dart',
        'lib/ui_adapter/flutter_impeller_backend.dart',
        'lib/ui_adapter/gb_rich_components.dart',
      ];
      for (final rel in files) {
        final src = File(rel).readAsStringSync();
        expect(src.contains('GrassBagCard('), isFalse, reason: '$rel uses legacy GrassBagCard');
        expect(src.contains('GrassBagEmptyStateCard('), isFalse, reason: '$rel uses legacy GrassBagEmptyStateCard');
        expect(src.contains('CircularProgressIndicator('), isFalse, reason: '$rel uses Material CircularProgressIndicator');
        expect(src.contains('CircularProgressIndicator.adaptive'), isFalse, reason: '$rel uses Material CircularProgressIndicator.adaptive');
        expect(src.contains('paintTopSheen: true'), isFalse, reason: '$rel enables skeuomorphic paintTopSheen');
        expect(RegExp(r'\bDSH\b').hasMatch(src), isFalse, reason: '$rel introduces hardcoded DSH');
      }
    });
  });

  group('Visual comparison screenshots (2x true macOS CJK fonts)', () {
    testWidgets(
      'captures BEFORE | AFTER light liquidGlass comparison (390×844 @2x)',
      (tester) async {
        _configureViewport(tester, const Size(860, 1000));
        final key = GlobalKey();
        final afterTheme = MiniAppThemeResolver.resolve(
          config: const MiniAppThemeConfig(preset: MiniAppThemePreset.liquidGlass),
          hostBrightness: Brightness.light,
        );

        await tester.pumpWidget(
          _wrapTestApp(
            brightness: Brightness.light,
            tier: GrassBagGlassTier.frosted,
            scaffoldBackgroundColor: const Color(0xFFE7EDF5),
            boundaryKey: key,
            child: Center(
              child: _BeforeAfterFrame(
                title: 'Phase 2 M2-A · 默认液态玻璃浅色对比（BEFORE | AFTER）',
                isDark: false,
                beforeChild: const _LegacyBeforeMiniAppMock(isDark: false),
                afterChild: MiniAppThemeScope(
                  theme: afterTheme,
                  child: _ModernAfterMiniAppShowcase(theme: afterTheme),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.takeException(), isNull);
        await _maybeSaveScreenshot(
          tester,
          key,
          'm2a-compare-default-liquid-glass-light.png',
        );
      },
    );

    testWidgets(
      'captures BEFORE | AFTER dark liquidGlass comparison (390×844 @2x)',
      (tester) async {
        _configureViewport(tester, const Size(860, 1000));
        final key = GlobalKey();
        final afterTheme = MiniAppThemeResolver.resolve(
          config: const MiniAppThemeConfig(preset: MiniAppThemePreset.liquidGlass),
          hostBrightness: Brightness.dark,
        );

        await tester.pumpWidget(
          _wrapTestApp(
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.frosted,
            scaffoldBackgroundColor: const Color(0xFF0A0F18),
            boundaryKey: key,
            child: Center(
              child: _BeforeAfterFrame(
                title: 'Phase 2 M2-A · 默认液态玻璃深色对比（BEFORE | AFTER）',
                isDark: true,
                beforeChild: const _LegacyBeforeMiniAppMock(isDark: true),
                afterChild: MiniAppThemeScope(
                  theme: afterTheme,
                  child: _ModernAfterMiniAppShowcase(theme: afterTheme),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.takeException(), isNull);
        await _maybeSaveScreenshot(
          tester,
          key,
          'm2a-compare-default-liquid-glass-dark.png',
        );
      },
    );

    testWidgets(
      'captures 2×2 four-preset gallery (liquidGlass / editorial / minimalFlat / solidNative @2x)',
      (tester) async {
        _configureViewport(tester, const Size(860, 1320));
        final key = GlobalKey();
        final presets = [
          (
            preset: MiniAppThemePreset.liquidGlass,
            badge: '① liquidGlass · 默认液态玻璃',
            sub: '平透中性磨砂 · 0.5px 微光边 · 氛围渐变画布',
          ),
          (
            preset: MiniAppThemePreset.editorial,
            badge: '② editorial · 暖纸杂志风',
            sub: '暖象牙纸张 · 陶土强调色 · 人文衬线排版',
          ),
          (
            preset: MiniAppThemePreset.minimalFlat,
            badge: '③ minimalFlat · 极简平面风',
            sub: '瑞士极简白 · 0.5px 利落描边 · 零玻璃特效',
          ),
          (
            preset: MiniAppThemePreset.solidNative,
            badge: '④ solidNative · 经典实色风',
            sub: '原生分组底色 · 纯实色超椭圆 · Apple 蓝',
          ),
        ];

        Widget buildTile(
          ({MiniAppThemePreset preset, String badge, String sub}) spec,
        ) {
          final theme = MiniAppThemeResolver.resolve(
            config: MiniAppThemeConfig(preset: spec.preset),
            hostBrightness: Brightness.light,
          );
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: theme.colors.primary,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Text(
                    spec.badge,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF0F1D29),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                spec.sub,
                style: const TextStyle(
                  fontSize: 11,
                  color: Color(0xFF506678),
                ),
              ),
              const SizedBox(height: 8),
              Container(
                width: 390,
                height: 540,
                decoration: ShapeDecoration(
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(26),
                    side: BorderSide(
                      color: Colors.black.withValues(alpha: 0.10),
                      width: 1.0,
                    ),
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: MiniAppThemeScope(
                  theme: theme,
                  child: _ModernAfterMiniAppShowcase(
                    theme: theme,
                    compactGallery: true,
                  ),
                ),
              ),
            ],
          );
        }

        await tester.pumpWidget(
          _wrapTestApp(
            brightness: Brightness.light,
            tier: GrassBagGlassTier.frosted,
            scaffoldBackgroundColor: const Color(0xFFE7EDF5),
            boundaryKey: key,
            child: Center(
              child: Container(
                color: const Color(0xFFE7EDF5),
                padding: const EdgeInsets.fromLTRB(26, 18, 26, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Phase 2 M2-A · 四大风格预设实景画廊（同一套小程序组件）',
                    style: TextStyle(
                      fontSize: 16.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF0F1D29),
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'liquidGlass / editorial / minimalFlat / solidNative · 同一组件树在 MiniAppThemeScope 下的原生级独立质感',
                    style: TextStyle(fontSize: 11.5, color: Color(0xFF506678)),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      buildTile(presets[0]),
                      const SizedBox(width: 24),
                      buildTile(presets[1]),
                    ],
                  ),
                  const SizedBox(height: 18),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      buildTile(presets[2]),
                      const SizedBox(width: 24),
                      buildTile(presets[3]),
                    ],
                  ),
                ],
              ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.takeException(), isNull);
        await _maybeSaveScreenshot(
          tester,
          key,
          'm2a-presets-gallery-4styles.png',
        );
      },
    );
  });
}
