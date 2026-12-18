import 'dart:convert';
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
import 'package:grassbag/ui_adapter/flutter_impeller_backend.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_navigation_shell.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/scripting_widget_renderer.dart';
import 'package:grassbag/ui_adapter/ui_backend.dart';

bool _fontsLoaded = false;
const List<String> _kFallbackFamilies = ['HiraginoSansGB', 'ArialUnicode'];

Future<void> _loadRealMacOsFontsIfPresent() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> loadSingle(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return;
    try {
      final bytes = await f.readAsBytes();
      final loader = FontLoader(family)
        ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
    } catch (_) {
      // Gracefully fall back on non-macOS or restricted CI hosts.
    }
  }

  await loadSingle('Roboto', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('.AppleSystemUIFont', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemText', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemDisplay', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle(
    'ArialUnicode',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  );

  final pkgConfig = File('.dart_tool/package_config.json');
  if (pkgConfig.existsSync()) {
    try {
      final raw = jsonDecode(await pkgConfig.readAsString());
      if (raw is Map && raw['packages'] is List) {
        for (final entry in raw['packages'] as List) {
          if (entry is Map && entry['name'] == 'cupertino_icons') {
            final rootUri = entry['rootUri']?.toString();
            if (rootUri != null && rootUri.isNotEmpty) {
              final uri = Uri.parse(rootUri);
              final pkgDir = uri.scheme == 'file'
                  ? Directory.fromUri(uri)
                  : Directory(
                      pkgConfig.parent.uri.resolve(rootUri).toFilePath(),
                    );
              final ttf = File('${pkgDir.path}/assets/CupertinoIcons.ttf');
              if (ttf.existsSync()) {
                await loadSingle(
                  'packages/cupertino_icons/CupertinoIcons',
                  ttf.path,
                );
                await loadSingle('CupertinoIcons', ttf.path);
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }

  final candidateMaterialPaths = <String>[
    if (Platform.environment['FLUTTER_ROOT'] != null)
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    '/Users/cake/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ];
  var dir = File(Platform.resolvedExecutable).parent;
  for (var i = 0; i < 8; i++) {
    candidateMaterialPaths.add(
      '${dir.path}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    );
    candidateMaterialPaths.add(
      '${dir.path}/artifacts/material_fonts/MaterialIcons-Regular.otf',
    );
    if (dir.parent.path == dir.path) break;
    dir = dir.parent;
  }
  for (final p in candidateMaterialPaths) {
    if (File(p).existsSync()) {
      await loadSingle('MaterialIcons', p);
      break;
    }
  }
}

ThemeData _buildHostTheme(Brightness brightness, {bool highContrast = false}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  final base = tokens.toMaterialTheme();
  return base.copyWith(
    textTheme: base.textTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: _kFallbackFamilies,
    ),
    primaryTextTheme: base.primaryTextTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: _kFallbackFamilies,
    ),
  );
}

Widget _wrapMiniAppTestHost({
  required Widget child,
  Brightness brightness = Brightness.light,
  MiniAppThemeConfig? themeConfig,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool disableAnimations = false,
  EdgeInsets safePadding = const EdgeInsets.only(top: 44, bottom: 20),
}) {
  final hostTheme = _buildHostTheme(brightness, highContrast: highContrast);
  final hostTokens = hostTheme.extension<GrassBagTokens>()!;
  final miniTheme = MiniAppThemeResolver.resolve(
    config: themeConfig,
    hostBrightness: brightness,
    hostTokens: hostTokens,
    hostGlassTier: tier,
    highContrast: highContrast,
    reduceMotion: disableAnimations,
  );
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: hostTheme,
    home: Builder(
      builder: (ctx) {
        final mq = MediaQuery.of(ctx);
        return MediaQuery(
          data: mq.copyWith(
            padding: safePadding,
            viewPadding: safePadding,
            highContrast: highContrast,
            disableAnimations: disableAnimations,
          ),
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
            child: GrassBagGlassTierScope(
              tier: tier,
              child: GrassBagUiAdapterScope(
                backend: FlutterImpellerUiBackend.instance,
                child: MiniAppThemeScope(
                  theme: miniTheme,
                  child: Scaffold(
                    backgroundColor: miniTheme.colors.background,
                    body: child,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}

Future<void> _captureBoundaryPng(
  WidgetTester tester,
  GlobalKey key,
  String outputPath, {
  double pixelRatio = 2.0,
}) async {
  await tester.runAsync(() async {
    final renderObj =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await renderObj.toImage(pixelRatio: pixelRatio);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final outFile = File(outputPath);
    outFile.parent.createSync(recursive: true);
    await outFile.writeAsBytes(byteData!.buffer.asUint8List());
  });
}

/// Painter rendering soft Apple-editorial atmospheric landscape layers (gentle
/// horizon silhouettes and diffused sunlight bloom) so BackdropFilter refracts
/// natural, refined photography tones rather than harsh neon blocks.
class _AppleEditorialLandscapePainter extends CustomPainter {
  const _AppleEditorialLandscapePainter({
    required this.glowColor,
    required this.ridgeBack,
    required this.ridgeFront,
    required this.sunOffset,
  });

  final Color glowColor;
  final Color ridgeBack;
  final Color ridgeFront;
  final Offset sunOffset;

  @override
  void paint(Canvas canvas, Size size) {
    final sunCenter = Offset(
      size.width * sunOffset.dx,
      size.height * sunOffset.dy,
    );
    final glowPaint = Paint()
      ..shader = ui.Gradient.radial(
        sunCenter,
        size.width * 0.52,
        [
          glowColor.withValues(alpha: 0.42),
          glowColor.withValues(alpha: 0.14),
          glowColor.withValues(alpha: 0.0),
        ],
        const [0.0, 0.52, 1.0],
      );
    canvas.drawCircle(sunCenter, size.width * 0.52, glowPaint);

    final backPath = Path()
      ..moveTo(0, size.height)
      ..lineTo(0, size.height * 0.64)
      ..quadraticBezierTo(
        size.width * 0.28,
        size.height * 0.40,
        size.width * 0.56,
        size.height * 0.58,
      )
      ..quadraticBezierTo(
        size.width * 0.80,
        size.height * 0.72,
        size.width,
        size.height * 0.48,
      )
      ..lineTo(size.width, size.height)
      ..close();
    canvas.drawPath(backPath, Paint()..color = ridgeBack);

    final frontPath = Path()
      ..moveTo(0, size.height)
      ..lineTo(0, size.height * 0.78)
      ..quadraticBezierTo(
        size.width * 0.36,
        size.height * 0.62,
        size.width * 0.68,
        size.height * 0.76,
      )
      ..quadraticBezierTo(
        size.width * 0.86,
        size.height * 0.84,
        size.width,
        size.height * 0.70,
      )
      ..lineTo(size.width, size.height)
      ..close();
    canvas.drawPath(frontPath, Paint()..color = ridgeFront);
  }

  @override
  bool shouldRepaint(covariant _AppleEditorialLandscapePainter oldDelegate) =>
      oldDelegate.glowColor != glowColor ||
      oldDelegate.ridgeBack != ridgeBack ||
      oldDelegate.ridgeFront != ridgeFront;
}

/// Refined Apple-grade atmospheric photography & editorial card stream designed
/// to pass directly beneath both the floating glass header and floating crystal
/// capsule TabBar / Sheet, demonstrating true optical refraction with natural,
/// calm, film-inspired palettes.
class _AppleEditorialFeed extends StatelessWidget {
  const _AppleEditorialFeed({
    required this.isDark,
    required this.controller,
    this.topPadding = 0.0,
    this.bottomPadding = 24.0,
  });

  final bool isDark;
  final ScrollController controller;
  final double topPadding;
  final double bottomPadding;

  @override
  Widget build(BuildContext context) {
    final cards = <({
      String tag,
      String title,
      String subtitle,
      List<Color> skyColors,
      Color glowColor,
      Color ridgeBack,
      Color ridgeFront,
      Offset sunOffset,
      IconData icon,
      String metric,
    })>[
      (
        tag: '北境峡湾',
        title: '晨雾海岸与冰川微光',
        subtitle: '清冽海蓝与淡银雾气自然滑过悬浮玻璃顶栏',
        skyColors: isDark
            ? const [Color(0xFF19354B), Color(0xFF234D66), Color(0xFF172C40)]
            : const [Color(0xFF6BA6C9), Color(0xFF4785AC), Color(0xFF2D658A)],
        glowColor: isDark ? const Color(0xFF7CD4F2) : const Color(0xFFFFF5E2),
        ridgeBack: isDark
            ? const Color(0xFF102436).withValues(alpha: 0.72)
            : const Color(0xFF215172).withValues(alpha: 0.42),
        ridgeFront: isDark
            ? const Color(0xFF0A1724).withValues(alpha: 0.86)
            : const Color(0xFF173D58).withValues(alpha: 0.56),
        sunOffset: const Offset(0.76, 0.24),
        icon: CupertinoIcons.wind,
        metric: '12°C',
      ),
      (
        tag: '京都苔庭',
        title: '雨后青杉与苔藓森林',
        subtitle: '柔和松绿与晨露浅金勾勒静谧层次感',
        skyColors: isDark
            ? const [Color(0xFF1A3A35), Color(0xFF235249), Color(0xFF142A27)]
            : const [Color(0xFF63A896), Color(0xFF40897A), Color(0xFF2A675D)],
        glowColor: isDark ? const Color(0xFF8BE2C6) : const Color(0xFFFFF7DC),
        ridgeBack: isDark
            ? const Color(0xFF122B27).withValues(alpha: 0.72)
            : const Color(0xFF1F584D).withValues(alpha: 0.42),
        ridgeFront: isDark
            ? const Color(0xFF0C1E1B).withValues(alpha: 0.88)
            : const Color(0xFF154038).withValues(alpha: 0.58),
        sunOffset: const Offset(0.26, 0.26),
        icon: CupertinoIcons.leaf_arrow_circlepath,
        metric: '24 分钟',
      ),
      (
        tag: '海岸黄昏',
        title: '大瑟尔暖沙与落日余晖',
        subtitle: '温润杏金与雾玫瑰暮色过渡自然而不刺眼',
        skyColors: isDark
            ? const [Color(0xFF4C3338), Color(0xFF684245), Color(0xFF2D2537)]
            : const [Color(0xFFD9957A), Color(0xFFC57B72), Color(0xFF8C667E)],
        glowColor: isDark ? const Color(0xFFF5BA8C) : const Color(0xFFFFEED9),
        ridgeBack: isDark
            ? const Color(0xFF2B1E28).withValues(alpha: 0.72)
            : const Color(0xFF6D485A).withValues(alpha: 0.42),
        ridgeFront: isDark
            ? const Color(0xFF1B141E).withValues(alpha: 0.88)
            : const Color(0xFF4C3346).withValues(alpha: 0.56),
        sunOffset: const Offset(0.72, 0.28),
        icon: CupertinoIcons.sun_haze_fill,
        metric: '黄金时刻',
      ),
      (
        tag: '静谧夜空',
        title: '阿尔卑斯星轨与松涛声景',
        subtitle: '深邃钴蓝与极光青雾柔和折射于液态透镜之下',
        skyColors: isDark
            ? const [Color(0xFF1E2D4F), Color(0xFF2D4673), Color(0xFF1A2540)]
            : const [Color(0xFF5D7BB0), Color(0xFF486399), Color(0xFF334978)],
        glowColor: isDark ? const Color(0xFF8EC5FC) : const Color(0xFFE6F0FF),
        ridgeBack: isDark
            ? const Color(0xFF121C35).withValues(alpha: 0.76)
            : const Color(0xFF283A66).withValues(alpha: 0.42),
        ridgeFront: isDark
            ? const Color(0xFF0C1326).withValues(alpha: 0.90)
            : const Color(0xFF1C2A4D).withValues(alpha: 0.58),
        sunOffset: const Offset(0.32, 0.22),
        icon: CupertinoIcons.moon_stars_fill,
        metric: '无损空间',
      ),
      (
        tag: '暖光工坊',
        title: '手冲耶加雪菲与晨间手记',
        subtitle: '亚麻琥珀与暖陶光影在底部悬浮胶囊中晶透呈现',
        skyColors: isDark
            ? const [Color(0xFF4A3828), Color(0xFF634A34), Color(0xFF32271E)]
            : const [Color(0xFFD4A373), Color(0xFFBC8658), Color(0xFF8C6242)],
        glowColor: isDark ? const Color(0xFFF3CFA4) : const Color(0xFFFFF4DF),
        ridgeBack: isDark
            ? const Color(0xFF2B2018).withValues(alpha: 0.72)
            : const Color(0xFF704C30).withValues(alpha: 0.40),
        ridgeFront: isDark
            ? const Color(0xFF1C1510).withValues(alpha: 0.88)
            : const Color(0xFF543822).withValues(alpha: 0.56),
        sunOffset: const Offset(0.70, 0.26),
        icon: CupertinoIcons.flame_fill,
        metric: '92°C · 1:15',
      ),
    ];

    return ListView.separated(
      controller: controller,
      padding: EdgeInsets.fromLTRB(16, topPadding, 16, bottomPadding),
      itemCount: cards.length,
      separatorBuilder: (_, __) => const SizedBox(height: 14),
      itemBuilder: (context, index) {
        final c = cards[index];
        return ClipRSuperellipse(
          borderRadius: BorderRadius.circular(24),
          child: SizedBox(
            height: 164,
            child: Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: c.skyColors,
                    ),
                  ),
                ),
                CustomPaint(
                  painter: _AppleEditorialLandscapePainter(
                    glowColor: c.glowColor,
                    ridgeBack: c.ridgeBack,
                    ridgeFront: c.ridgeFront,
                    sunOffset: c.sunOffset,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: ShapeDecoration(
                              color: Colors.white.withValues(alpha: 0.20),
                              shape: StadiumBorder(
                                side: BorderSide(
                                  color: Colors.white.withValues(alpha: 0.24),
                                  width: 0.5,
                                ),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(c.icon, size: 12.5, color: Colors.white),
                                const SizedBox(width: 5),
                                Text(
                                  c.tag,
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: Colors.white,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Spacer(),
                          Text(
                            c.metric,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              fontFeatures: const [FontFeature.tabularFigures()],
                              color: Colors.white.withValues(alpha: 0.90),
                            ),
                          ),
                        ],
                      ),
                      const Spacer(),
                      Text(
                        c.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 19.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.35,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        c.subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.38,
                          color: Colors.white.withValues(alpha: 0.86),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Faithful pre-M2B legacy visual shell (static uncollapsed opaque full-width
/// nav bar + docked dark-gray rectangular TabBar in a rigid Column) for
/// `BEFORE | AFTER` golden comparison boards.
class _LegacyNavAndDockedTabShowcase extends StatelessWidget {
  const _LegacyNavAndDockedTabShowcase({
    required this.isDark,
    required this.scrollController,
  });

  final bool isDark;
  final ScrollController scrollController;

  @override
  Widget build(BuildContext context) {
    final bg = isDark ? const Color(0xFF141923) : const Color(0xFFF3F6FA);
    final navBg = isDark
        ? const Color(0xD40F141E)
        : Colors.white.withValues(alpha: 0.82);
    final tabBg = isDark
        ? const Color(0xE810141D)
        : Colors.white.withValues(alpha: 0.90);
    final textCol = isDark ? const Color(0xFFEFF2F7) : const Color(0xFF0F1D29);
    final mutedCol = isDark
        ? Colors.white.withValues(alpha: 0.56)
        : const Color(0xFF6B7280);
    final accent = isDark ? const Color(0xFF56B0EE) : const Color(0xFF1F5F87);
    final sep = isDark
        ? Colors.white.withValues(alpha: 0.12)
        : Colors.black.withValues(alpha: 0.08);

    const tabSpecs = [
      (CupertinoIcons.compass_fill, '探索'),
      (CupertinoIcons.sparkles, '灵感'),
      (CupertinoIcons.chart_bar_fill, '数据'),
      (CupertinoIcons.person_crop_circle, '我的'),
    ];

    return Container(
      color: bg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(16, 48, 16, 10),
            decoration: BoxDecoration(
              color: navBg,
              border: Border(bottom: BorderSide(color: sep, width: 0.5)),
            ),
            child: Row(
              children: [
                Text(
                  '漫游画廊',
                  style: TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.6,
                    color: textCol,
                  ),
                ),
                const Spacer(),
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.10)
                        : Colors.black.withValues(alpha: 0.06),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    CupertinoIcons.slider_horizontal_3,
                    size: 16,
                    color: accent,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: _AppleEditorialFeed(
              isDark: isDark,
              controller: scrollController,
              topPadding: 12,
              bottomPadding: 20,
            ),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 22),
            decoration: BoxDecoration(
              color: tabBg,
              border: Border(top: BorderSide(color: sep, width: 0.5)),
            ),
            child: Row(
              children: [
                for (var i = 0; i < tabSpecs.length; i++)
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          tabSpecs[i].$1,
                          size: 22,
                          color: i == 0 ? accent : mutedCol,
                        ),
                        const SizedBox(height: 2.5),
                        Text(
                          tabSpecs[i].$2,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: i == 0 ? FontWeight.w600 : FontWeight.w500,
                            color: i == 0 ? accent : mutedCol,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Upgraded v2 Apple iOS 26/27 showcase:
/// - Edge-less feathered top + floating optical Liquid Glass title capsule +
///   independent floating circular Liquid Glass leading/trailing buttons
/// - Floating optical crystal Liquid Glass capsule TabBar + luminous bright
///   Active Droplet Lens (zero muddy gray/brown tint, zero 45° slash)
/// - Sophisticated Apple editorial landscape cards flowing behind BOTH bars!
class _UpgradedNavAndFloatingTabShowcase extends StatelessWidget {
  const _UpgradedNavAndFloatingTabShowcase({
    required this.brightness,
    required this.scrollController,
  });

  final Brightness brightness;
  final ScrollController scrollController;

  @override
  Widget build(BuildContext context) {
    final isDark = brightness == Brightness.dark;
    final hostTheme = _buildHostTheme(brightness);
    final hostTokens = hostTheme.extension<GrassBagTokens>()!;
    final miniTheme = MiniAppThemeResolver.resolve(
      hostBrightness: brightness,
      hostTokens: hostTokens,
      hostGlassTier: GrassBagGlassTier.liquid,
    );
    const safePad = EdgeInsets.only(top: 44, bottom: 18);

    return Theme(
      data: hostTheme,
      child: MediaQuery(
        data: MediaQuery.of(context).copyWith(
          padding: safePad,
          viewPadding: safePad,
        ),
        child: GrassBagGlassTierScope(
          tier: GrassBagGlassTier.liquid,
          child: MiniAppThemeScope(
            theme: miniTheme,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    miniTheme.colors.backgroundTop,
                    miniTheme.colors.backgroundBottom,
                  ],
                ),
              ),
              child: ScriptingFloatingGlassTabBar(
                selectedIndex: 0,
                onSelected: (_) {},
                style: ScriptingTabBarStyle.floating,
                tier: GrassBagGlassTier.liquid,
                items: const [
                  ScriptingTabBarItem(
                    label: '探索',
                    icon: CupertinoIcons.compass_fill,
                    badge: '3',
                  ),
                  ScriptingTabBarItem(
                    label: '灵感',
                    icon: CupertinoIcons.sparkles,
                  ),
                  ScriptingTabBarItem(
                    label: '数据',
                    icon: CupertinoIcons.chart_bar_fill,
                  ),
                  ScriptingTabBarItem(
                    label: '我的',
                    icon: CupertinoIcons.person_crop_circle,
                  ),
                ],
                children: [
                  ScriptingCollapsibleNavBar(
                    title: '漫游画廊',
                    displayMode: ScriptingNavTitleDisplayMode.large,
                    initialScrollOffset: 96.0,
                    tier: GrassBagGlassTier.liquid,
                    leading: [
                      ScriptingIos27GlassCircleButton(
                        icon: CupertinoIcons.chevron_back,
                        iconColor: isDark
                            ? miniTheme.colors.primaryHi
                            : miniTheme.colors.primary,
                        theme: miniTheme,
                        onTap: () {},
                      ),
                    ],
                    trailing: [
                      ScriptingIos27GlassCircleButton(
                        icon: CupertinoIcons.slider_horizontal_3,
                        iconColor: isDark
                            ? miniTheme.colors.primaryHi
                            : miniTheme.colors.primary,
                        theme: miniTheme,
                        onTap: () {},
                      ),
                    ],
                    bodyBuilder: (ctx, topReserved) => _AppleEditorialFeed(
                      isDark: isDark,
                      controller: scrollController,
                      topPadding: topReserved + 6,
                      bottomPadding: MediaQuery.paddingOf(ctx).bottom + 24,
                    ),
                  ),
                  const Center(child: Text('灵感')),
                  const Center(child: Text('数据')),
                  const Center(child: Text('我的')),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Upgraded v2 Frameless Open Multi-Detent Liquid Glass Sheet (`medium` 52%):
/// ZERO heavy box-in-box cards inside the crystal sheet — clean open grouped
/// typography, iOS 27 sliding droplet segmented control, crisp hairlines, and
/// restrained capsule primary/secondary actions over 0.95 depth-receded backdrop.
class _UpgradedInteractiveSheetShowcase extends StatelessWidget {
  const _UpgradedInteractiveSheetShowcase({
    required this.brightness,
    required this.scrollController,
  });

  final Brightness brightness;
  final ScrollController scrollController;

  @override
  Widget build(BuildContext context) {
    final hostTheme = _buildHostTheme(brightness);
    final hostTokens = hostTheme.extension<GrassBagTokens>()!;
    final miniTheme = MiniAppThemeResolver.resolve(
      hostBrightness: brightness,
      hostTokens: hostTokens,
      hostGlassTier: GrassBagGlassTier.liquid,
    );
    const safePad = EdgeInsets.only(top: 44, bottom: 18);

    return Theme(
      data: hostTheme,
      child: MediaQuery(
        data: MediaQuery.of(context).copyWith(
          padding: safePad,
          viewPadding: safePad,
        ),
        child: GrassBagGlassTierScope(
          tier: GrassBagGlassTier.liquid,
          child: GrassBagUiAdapterScope(
            backend: FlutterImpellerUiBackend.instance,
            child: MiniAppThemeScope(
              theme: miniTheme,
              child: ScriptingInteractiveSheet(
                isPresented: true,
                title: '画廊滤镜与导出',
                detents: const [
                  ScriptingSheetDetent.medium,
                  ScriptingSheetDetent.large,
                ],
                initialDetent: ScriptingSheetDetent.medium,
                tier: GrassBagGlassTier.liquid,
                backgroundChild: _UpgradedNavAndFloatingTabShowcase(
                  brightness: brightness,
                  scrollController: scrollController,
                ),
                sheetChild: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '色彩风格',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.2,
                        color: miniTheme.colors.textMuted,
                      ),
                    ),
                    const SizedBox(height: 8),
                    ScriptingIos27SegmentedControl(
                      labels: const ['原彩 HDR', '清透冷调', '暖纸胶片'],
                      selectedIndex: 0,
                      onSelected: (_) {},
                    ),
                    const SizedBox(height: 18),
                    Divider(
                      height: 0.5,
                      thickness: 0.5,
                      color: miniTheme.colors.border,
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        GrassBagFrostedIconBadge(
                          icon: CupertinoIcons.sparkles,
                          accent: miniTheme.colors.primary,
                          size: 36,
                          iconSize: 17,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '无损实况与光学色域',
                                style: TextStyle(
                                  fontSize: 14.8,
                                  fontWeight: FontWeight.w600,
                                  color: miniTheme.colors.text,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '保留 Display P3 广色域与 120Hz 景深元数据',
                                style: TextStyle(
                                  fontSize: 12.2,
                                  color: miniTheme.colors.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        CupertinoSwitch(
                          value: true,
                          activeTrackColor: miniTheme.colors.primary,
                          onChanged: (_) {},
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Divider(
                      height: 0.5,
                      thickness: 0.5,
                      color: miniTheme.colors.border,
                    ),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '导出画质',
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w500,
                            color: miniTheme.colors.text,
                          ),
                        ),
                        Text(
                          '96% · 4.2 MB',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: miniTheme.colors.primary,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),
                    Row(
                      children: [
                        Expanded(
                          child: GrassBagIos27ActionButton(
                            label: '重置参数',
                            variant: GrassBagIos27ButtonStyle.secondary,
                            height: 42,
                            expanded: true,
                            onTap: () {},
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          flex: 2,
                          child: GrassBagIos27ActionButton(
                            label: '应用并导出',
                            icon: CupertinoIcons.arrow_down_circle_fill,
                            variant: GrassBagIos27ButtonStyle.primary,
                            height: 42,
                            expanded: true,
                            onTap: () {},
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Builds a rich real `ScriptingVNodeRenderer` showcase exercising ALL upgraded
/// iOS 27 core components: HeroCard (GrassBagFrostedIconBadge), MetricCard grid
/// (tabularFigures), SegmentedControl, SearchBar, TextField, Buttons (primary /
/// secondary / bordered / glass / destructive / ghost), Toggle, Slider, Chip,
/// Badge with semantic dot, and Frameless EmptyState.
ScriptingVNode _buildAllComponentsShowcaseVNode() {
  return ScriptingVNode(
    tag: 'NavigationStack',
    props: const {'navigationTitle': '组件总览'},
    children: [
      ScriptingVNode(
        tag: 'VStack',
        props: const {'spacing': 12},
        children: [
          ScriptingVNode(
            tag: 'HeroCard',
            props: const {
              'title': 'iOS 27 全组件质感统一',
              'subtitle': '清透中性玻璃面 · 柔焦微磨砂徽章 · 零对角反光斜杠',
              'icon': 'sparkles',
              'badge': '旗舰版',
              'tone': 'accent',
            },
          ),
          ScriptingVNode(
            tag: 'HStack',
            props: const {'spacing': 10},
            children: [
              ScriptingVNode(
                tag: 'MetricCard',
                props: const {
                  'label': '渲染帧率',
                  'value': '120 fps',
                  'delta': '+100%',
                  'icon': 'bolt',
                  'tone': 'ok',
                },
              ),
              ScriptingVNode(
                tag: 'MetricCard',
                props: const {
                  'label': '光学折射',
                  'value': '26.0 σ',
                  'delta': 'iOS 27',
                  'icon': 'sparkles',
                  'tone': 'accent',
                },
              ),
            ],
          ),
          ScriptingVNode(
            tag: 'SegmentedControl',
            props: const {
              'options': ['液态玻璃', '极简平面', '杂志暖纸'],
              'value': 0,
            },
          ),
          ScriptingVNode(
            tag: 'SearchBar',
            props: const {'placeholder': '搜索组件与材质参数…'},
          ),
          ScriptingVNode(
            tag: 'TextField',
            props: const {
              'title': '主题命名',
              'placeholder': '输入小程序品牌名称…',
              'value': 'Nordic Mist Gallery',
            },
          ),
          ScriptingVNode(
            tag: 'HStack',
            props: const {'spacing': 8},
            children: [
              ScriptingVNode(
                tag: 'Button',
                props: const {'title': '主操作', 'buttonStyle': 'primary'},
              ),
              ScriptingVNode(
                tag: 'Button',
                props: const {'title': '液态', 'buttonStyle': 'glass'},
              ),
              ScriptingVNode(
                tag: 'Button',
                props: const {'title': '轻色', 'buttonStyle': 'bordered'},
              ),
              ScriptingVNode(
                tag: 'Button',
                props: const {'title': '删除', 'role': 'destructive'},
              ),
            ],
          ),
          ScriptingVNode(
            tag: 'Section',
            props: const {'header': '交互控件与状态徽标'},
            children: [
              ScriptingVNode(
                tag: 'Toggle',
                props: const {
                  'title': '动态景深与跟手阻尼',
                  'systemImage': 'sparkles',
                  'value': true,
                },
              ),
              ScriptingVNode(
                tag: 'Slider',
                props: const {
                  'label': '磨砂折射强度',
                  'value': 72,
                  'min': 0,
                  'max': 100,
                  'unit': '%',
                },
              ),
              ScriptingVNode(
                tag: 'HStack',
                props: const {'spacing': 8},
                children: [
                  ScriptingVNode(
                    tag: 'Badge',
                    props: const {'label': '在线', 'tone': 'ok', 'dot': true},
                  ),
                  ScriptingVNode(
                    tag: 'Chip',
                    props: const {'label': '光学玻璃', 'selected': true},
                  ),
                  ScriptingVNode(
                    tag: 'Chip',
                    props: const {'label': '高对比适配', 'selected': false},
                  ),
                ],
              ),
            ],
          ),
          ScriptingVNode(
            tag: 'EmptyState',
            props: const {
              'icon': 'tray',
              'title': '无框悬浮微磨砂空态',
              'subtitle': '70dp 超椭圆柔焦徽章与克制胶囊操作',
              'actionLabel': '新建画布',
            },
          ),
        ],
      ),
    ],
  );
}

class _AllComponentsPhoneShowcase extends StatelessWidget {
  const _AllComponentsPhoneShowcase({
    required this.brightness,
    required this.engine,
  });

  final Brightness brightness;
  final ScriptingEngine engine;

  @override
  Widget build(BuildContext context) {
    final hostTheme = _buildHostTheme(brightness);
    final hostTokens = hostTheme.extension<GrassBagTokens>()!;
    final miniTheme = MiniAppThemeResolver.resolve(
      hostBrightness: brightness,
      hostTokens: hostTokens,
      hostGlassTier: GrassBagGlassTier.liquid,
    );
    const safePad = EdgeInsets.only(top: 38, bottom: 16);

    return Theme(
      data: hostTheme,
      child: MediaQuery(
        data: MediaQuery.of(context).copyWith(
          padding: safePad,
          viewPadding: safePad,
        ),
        child: GrassBagGlassTierScope(
          tier: GrassBagGlassTier.liquid,
          child: GrassBagUiAdapterScope(
            backend: FlutterImpellerUiBackend.instance,
            child: MiniAppThemeScope(
              theme: miniTheme,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      miniTheme.colors.backgroundTop,
                      miniTheme.colors.backgroundBottom,
                    ],
                  ),
                ),
                child: ScriptingVNodeRenderer(
                  node: _buildAllComponentsShowcaseVNode(),
                  engine: engine,
                  tier: GrassBagGlassTier.liquid,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Widget _buildPhoneBezel({
  required String badge,
  required String caption,
  required bool isDarkBoard,
  required Widget child,
}) {
  final labelCol = isDarkBoard ? const Color(0xFFEFF2F7) : const Color(0xFF0F1D29);
  final subCol = isDarkBoard ? const Color(0xFF9BA8BE) : const Color(0xFF475B6F);
  final badgeBg = badge == 'BEFORE'
      ? (isDarkBoard ? const Color(0xFF394254) : const Color(0xFF6B7280))
      : (isDarkBoard ? const Color(0xFF1F6E9C) : const Color(0xFF1F5F87));

  return Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 390),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: ShapeDecoration(
                color: badgeBg,
                shape: const StadiumBorder(),
              ),
              child: Text(
                badge,
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.6,
                  color: Colors.white,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                caption,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.0,
                  fontWeight: FontWeight.w600,
                  color: labelCol,
                ),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 10),
      Container(
        width: 390,
        height: 844,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(42),
          border: Border.all(
            color: isDarkBoard
                ? Colors.white.withValues(alpha: 0.16)
                : Colors.black.withValues(alpha: 0.12),
            width: 1.2,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDarkBoard ? 0.34 : 0.10),
              blurRadius: 24,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(41),
          child: child,
        ),
      ),
      const SizedBox(height: 6),
      Text(
        '390 × 844 pt @2x',
        style: TextStyle(fontSize: 11, color: subCol),
      ),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final captureDir = Platform.environment['GB_M2B_CAPTURE_DIR']?.trim() ?? '';

  group('M2-B v2 iOS 27 Navigation Shell & Full Component Suite', () {
    testWidgets(
      'TabView preserves tab subtree & scroll offset via IndexedStack across tab switches',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final engine = ScriptingEngine(
          files: const {'index.tsx': ''},
          entryFile: 'index.tsx',
          hostBindingsBuilder: (_) => const <String, Object?>{},
        );
        addTearDown(engine.dispose);

        final vnode = ScriptingVNode(
          tag: 'TabView',
          props: const {'tabBarStyle': 'floating'},
          children: [
            ScriptingVNode(
              tag: 'Tab',
              props: const {'title': '探索', 'systemImage': 'compass', 'badge': '3'},
              children: [
                ScriptingVNode(
                  tag: 'List',
                  children: [
                    for (var i = 0; i < 24; i++)
                      ScriptingVNode(
                        tag: 'Text',
                        children: ['探索条目 #$i'],
                      ),
                  ],
                ),
              ],
            ),
            ScriptingVNode(
              tag: 'Tab',
              props: const {'title': '收藏', 'systemImage': 'star'},
              children: [
                ScriptingVNode(
                  tag: 'VStack',
                  children: [
                    ScriptingVNode(
                      tag: 'Text',
                      children: const ['我的收藏页面'],
                    ),
                  ],
                ),
              ],
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapMiniAppTestHost(
            child: ScriptingVNodeRenderer(
              node: vnode,
              engine: engine,
              tier: GrassBagGlassTier.liquid,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('scripting-floating-tab-bar')),
          findsOneWidget,
        );
        expect(find.byType(IndexedStack), findsOneWidget);
        expect(find.text('3'), findsOneWidget);

        final tab0Scrollable = find.byType(Scrollable).first;
        await tester.drag(tab0Scrollable, const Offset(0, -320));
        await tester.pumpAndSettle();

        final savedOffset =
            tester.state<ScrollableState>(tab0Scrollable).position.pixels;
        expect(savedOffset, greaterThan(120.0));

        await tester.tap(find.byKey(const ValueKey('scripting-tab-item-1')));
        await tester.pumpAndSettle();
        expect(find.text('我的收藏页面'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('scripting-tab-item-0')));
        await tester.pumpAndSettle();

        final scrollStateAfter = tester.state<ScrollableState>(
          find.byType(Scrollable).first,
        );
        expect(scrollStateAfter.position.pixels, closeTo(savedOffset, 1.0));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'TabView supports docked and hidden tabBarStyle and theme degradation',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          _wrapMiniAppTestHost(
            themeConfig: const MiniAppThemeConfig(
              preset: MiniAppThemePreset.editorial,
            ),
            child: ScriptingFloatingGlassTabBar(
              selectedIndex: 0,
              onSelected: (_) {},
              style: ScriptingTabBarStyle.docked,
              items: const [
                ScriptingTabBarItem(
                  label: '首页',
                  icon: CupertinoIcons.house_fill,
                ),
                ScriptingTabBarItem(
                  label: '设置',
                  icon: CupertinoIcons.gear,
                ),
              ],
              children: const [
                Center(child: Text('杂志暖纸首页')),
                Center(child: Text('设置页')),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('scripting-docked-tab-bar')),
          findsOneWidget,
        );
        // Editorial docked bar still mounts real GrassBagGlass on floating chrome
        expect(find.byType(GrassBagGlass), findsOneWidget);

        await tester.pumpWidget(
          _wrapMiniAppTestHost(
            child: ScriptingFloatingGlassTabBar(
              selectedIndex: 0,
              onSelected: (_) {},
              style: ScriptingTabBarStyle.hidden,
              items: const [
                ScriptingTabBarItem(
                  label: '首页',
                  icon: CupertinoIcons.house_fill,
                ),
                ScriptingTabBarItem(
                  label: '设置',
                  icon: CupertinoIcons.gear,
                ),
              ],
              children: const [
                Center(child: Text('沉浸无底栏视图')),
                Center(child: Text('隐藏页')),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('scripting-floating-tab-bar')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('scripting-docked-tab-bar')),
          findsNothing,
        );
        expect(find.text('沉浸无底栏视图'), findsOneWidget);
      },
    );

    testWidgets(
      'Nested NavigationStack pushes detail with floating glass breadcrumb back, left-edge swipe pop, and preserves root scroll position',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final engine = ScriptingEngine(
          files: const {'index.tsx': ''},
          entryFile: 'index.tsx',
          hostBindingsBuilder: (_) => const <String, Object?>{},
        );
        addTearDown(engine.dispose);

        final detailNode = ScriptingVNode(
          tag: 'VStack',
          children: [
            ScriptingVNode(
              tag: 'Text',
              children: const ['详情页核心内容'],
            ),
          ],
        );

        final rootNode = ScriptingVNode(
          tag: 'NavigationStack',
          props: const {'navigationTitle': '精选画廊'},
          children: [
            ScriptingVNode(
              tag: 'VStack',
              props: const {'spacing': 12},
              children: [
                for (var i = 0; i < 6; i++)
                  ScriptingVNode(
                    tag: 'Text',
                    props: const {'padding': 18},
                    children: ['前置卡片 #$i'],
                  ),
                ScriptingVNode(
                  tag: 'NavigationLink',
                  props: {
                    'title': '极光详情页',
                    'destination': detailNode,
                  },
                ),
                for (var i = 0; i < 16; i++)
                  ScriptingVNode(
                    tag: 'Text',
                    props: const {'padding': 18},
                    children: ['后续卡片 #$i'],
                  ),
              ],
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapMiniAppTestHost(
            child: ScriptingVNodeRenderer(
              node: rootNode,
              engine: engine,
              tier: GrassBagGlassTier.liquid,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final rootScrollable = find.byType(Scrollable).first;
        await tester.drag(rootScrollable, const Offset(0, -180));
        await tester.pumpAndSettle();
        final savedRootOffset =
            tester.state<ScrollableState>(rootScrollable).position.pixels;
        expect(savedRootOffset, greaterThan(80.0));

        await tester.tap(find.text('极光详情页'));
        await tester.pumpAndSettle();

        expect(find.text('详情页核心内容'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('scripting-nav-breadcrumb-back')),
          findsOneWidget,
        );
        expect(find.text('精选画廊'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('scripting-nav-breadcrumb-back')),
        );
        await tester.pumpAndSettle();

        expect(find.text('详情页核心内容'), findsNothing);
        expect(
          tester.state<ScrollableState>(find.byType(Scrollable).first).position.pixels,
          closeTo(savedRootOffset, 1.0),
        );

        await tester.tap(find.text('极光详情页'));
        await tester.pumpAndSettle();
        expect(find.text('详情页核心内容'), findsOneWidget);

        await tester.dragFrom(const Offset(8, 420), const Offset(300, 0));
        await tester.pumpAndSettle();

        expect(find.text('详情页核心内容'), findsNothing);
        expect(
          tester.state<ScrollableState>(find.byType(Scrollable).first).position.pixels,
          closeTo(savedRootOffset, 1.0),
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'ScriptingCollapsibleNavBar collapses LargeTitle into floating iOS 27 optical glass title capsule on scroll',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final controller = ScrollController();
        addTearDown(controller.dispose);
        double reportedCollapse = 0.0;

        await tester.pumpWidget(
          _wrapMiniAppTestHost(
            child: ScriptingCollapsibleNavBar(
              title: '漫游画廊',
              displayMode: ScriptingNavTitleDisplayMode.large,
              onScrollCollapseChanged: (v) => reportedCollapse = v,
              bodyBuilder: (ctx, topReserved) => _AppleEditorialFeed(
                isDark: false,
                controller: controller,
                topPadding: topReserved + 8,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('scripting-collapsible-nav-large-title')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('scripting-collapsible-nav-title-capsule')),
          findsNothing,
        );
        expect(find.byType(GrassBagGlass), findsNothing);

        controller.jumpTo(120.0);
        await tester.pumpAndSettle();

        expect(reportedCollapse, closeTo(1.0, 0.01));
        expect(
          find.byKey(const ValueKey('scripting-collapsible-nav-large-title')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('scripting-collapsible-nav-title-capsule')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('scripting-collapsible-nav-inline-title')),
          findsOneWidget,
        );
        expect(find.byType(GrassBagGlass), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'ScriptingInteractiveSheet supports medium/large detent dragging, depth recession, dismiss, and reduceMotion fallback',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final detentLog = <ScriptingSheetDetent>[];
        var dismissed = false;

        await tester.pumpWidget(
          _wrapMiniAppTestHost(
            child: ScriptingInteractiveSheet(
              isPresented: true,
              title: '滤镜与导出',
              detents: const [
                ScriptingSheetDetent.medium,
                ScriptingSheetDetent.large,
              ],
              initialDetent: ScriptingSheetDetent.medium,
              onDetentChanged: detentLog.add,
              onDismiss: () => dismissed = true,
              backgroundChild: const ColoredBox(
                color: Color(0xFF4785AC),
                child: Center(child: Text('底层画布')),
              ),
              sheetChild: const Text('半屏内容区'),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final surfaceFinder = find.byKey(
          const ValueKey('scripting-interactive-sheet-surface'),
        );
        expect(tester.getSize(surfaceFinder).height, closeTo(844 * 0.52, 4.0));

        final depthScale = tester.widget<AnimatedScale>(
          find.byKey(const ValueKey('scripting-interactive-sheet-depth-stage')),
        );
        expect(depthScale.scale, closeTo(0.95, 0.001));
        expect(find.byType(GrassBagGlass), findsOneWidget);

        final grabberFinder = find.byKey(
          const ValueKey('scripting-interactive-sheet-grabber'),
        );
        await tester.drag(grabberFinder, const Offset(0, -180));
        await tester.pumpAndSettle();

        expect(detentLog, contains(ScriptingSheetDetent.large));
        expect(tester.getSize(surfaceFinder).height, closeTo(844 * 0.90, 4.0));

        await tester.drag(grabberFinder, const Offset(0, 120));
        await tester.pumpAndSettle();
        expect(detentLog.last, ScriptingSheetDetent.medium);
        expect(tester.getSize(surfaceFinder).height, closeTo(844 * 0.52, 4.0));

        await tester.drag(grabberFinder, const Offset(0, 260));
        await tester.pumpAndSettle();
        expect(dismissed, isTrue);

        await tester.pumpWidget(
          _wrapMiniAppTestHost(
            disableAnimations: true,
            child: ScriptingInteractiveSheet(
              isPresented: true,
              title: '无动效弹层',
              detents: const [ScriptingSheetDetent.medium],
              backgroundChild: const Center(child: Text('底层画布')),
              sheetChild: const Text('精简动效内容'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AnimatedScale), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'All core Scripting components render using unified iOS 27 primitives (HeroCard, MetricCard, Buttons, TextField, SearchBar, SegmentedControl, Toggle, Slider, Chip, Badge, EmptyState, Alert)',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final engine = ScriptingEngine(
          files: const {'index.tsx': ''},
          entryFile: 'index.tsx',
          hostBindingsBuilder: (_) => const <String, Object?>{},
        );
        addTearDown(engine.dispose);

        await tester.pumpWidget(
          _wrapMiniAppTestHost(
            child: ScriptingVNodeRenderer(
              node: _buildAllComponentsShowcaseVNode(),
              engine: engine,
              tier: GrassBagGlassTier.liquid,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(GrassBagFrostedIconBadge), findsWidgets);
        expect(find.byType(GrassBagNeutralGlassCard), findsWidgets);
        expect(find.byType(GrassBagFramelessEmptyState), findsOneWidget);
        expect(find.byType(ScriptingIos27SegmentedControl), findsOneWidget);
        expect(
          find.byKey(const ValueKey('scripting-ios27-search-bar')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('scripting-ios27-text-field')),
          findsOneWidget,
        );
        // Zero legacy saturated GrassBagSquircleIcon in HeroCard/MetricCard/NavigationLink!
        expect(find.byType(GrassBagSquircleIcon), findsNothing);

        // Also verify iOS 27 Liquid Glass Alert Dialog renders cleanly with BackdropFilter & capsule buttons.
        final alertNode = ScriptingVNode(
          tag: 'VStack',
          props: const {
            'alert': {
              'isPresented': true,
              'title': '确认导出',
              'message': '将以原生光学色域保存至相册',
              'actions': [
                {'title': '取消'},
                {'title': '立即导出'},
              ],
            },
          },
          children: [
            ScriptingVNode(tag: 'Text', children: const ['主页面内容']),
          ],
        );

        await tester.pumpWidget(
          _wrapMiniAppTestHost(
            child: ScriptingVNodeRenderer(
              node: alertNode,
              engine: engine,
              tier: GrassBagGlassTier.liquid,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('scripting-ios27-alert-dialog')),
          findsOneWidget,
        );
        expect(find.byType(GrassBagGlass), findsOneWidget);
        expect(find.text('立即导出'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'ThemeProvider VNode bridges to MiniAppThemeScope and renderer/shell contain zero hardcoded hex colors or paintTopSheen: true',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final engine = ScriptingEngine(
          files: const {'index.tsx': ''},
          entryFile: 'index.tsx',
          hostBindingsBuilder: (_) => const <String, Object?>{},
        );
        addTearDown(engine.dispose);

        final themedVNode = ScriptingVNode(
          tag: 'ThemeProvider',
          props: const {
            'theme': {
              'preset': 'editorial',
              'accentColor': '#B85D3B',
            },
          },
          children: [
            ScriptingVNode(
              tag: 'TabView',
              props: const {'tabBarStyle': 'floating'},
              children: [
                ScriptingVNode(
                  tag: 'Tab',
                  props: const {'title': '阅读', 'systemImage': 'book'},
                  children: [
                    ScriptingVNode(
                      tag: 'Text',
                      children: const ['杂志暖纸阅读页'],
                    ),
                  ],
                ),
                ScriptingVNode(
                  tag: 'Tab',
                  props: const {'title': '目录', 'systemImage': 'list.bullet'},
                  children: [
                    ScriptingVNode(
                      tag: 'Text',
                      children: const ['目录页'],
                    ),
                  ],
                ),
              ],
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapMiniAppTestHost(
            child: ScriptingVNodeRenderer(
              node: themedVNode,
              engine: engine,
              tier: GrassBagGlassTier.liquid,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final tabBarCtx = tester.element(
          find.byType(ScriptingFloatingGlassTabBar),
        );
        final resolved = MiniAppThemeScope.maybeOf(tabBarCtx);
        expect(resolved, isNotNull);
        expect(resolved!.preset, MiniAppThemePreset.editorial);
        expect(resolved.surfaceStyle, MiniAppSurfaceStyle.solid);
        // Floating Dock chrome mounts real optical Liquid Glass even on editorial content preset
        final hasRealGlass = find.byType(KyantInteractiveGlassSurface).evaluate().isNotEmpty ||
            find.byType(GrassBagGlass).evaluate().isNotEmpty;
        expect(hasRealGlass, isTrue);

        final rendererSrc =
            File('lib/ui_adapter/scripting_widget_renderer.dart').readAsStringSync();
        final shellSrc =
            File('lib/ui_adapter/scripting_navigation_shell.dart').readAsStringSync();

        final hexColorPattern = RegExp(r'Color\(0x[0-9A-Fa-f]{8}\)');
        final topSheenTruePattern = RegExp(r'paintTopSheen\s*:\s*true');

        expect(hexColorPattern.allMatches(rendererSrc).length, 0);
        expect(hexColorPattern.allMatches(shellSrc).length, 0);
        expect(topSheenTruePattern.allMatches(rendererSrc).length, 0);
        expect(topSheenTruePattern.allMatches(shellSrc).length, 0);
      },
    );

    testWidgets(
      'Renders 3 v2 retina 2x Apple iOS 27 real-Chinese-font comparison boards when GB_M2B_CAPTURE_DIR is set',
      (tester) async {
        if (captureDir.isNotEmpty) {
          await tester.runAsync(_loadRealMacOsFontsIfPresent);
        }

        // 1. Light BEFORE | AFTER: Floating Liquid Glass Header + Crystal Droplet Lens TabBar
        final lightBoardKey = GlobalKey();
        final lightBeforeCtrl = ScrollController(initialScrollOffset: 68.0);
        final lightAfterCtrl = ScrollController(initialScrollOffset: 96.0);
        addTearDown(lightBeforeCtrl.dispose);
        addTearDown(lightAfterCtrl.dispose);

        await tester.binding.setSurfaceSize(const Size(960, 980));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _buildHostTheme(Brightness.light),
            home: DefaultTextStyle.merge(
              style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
              child: Scaffold(
                backgroundColor: const Color(0xFFEAF0F6),
                body: Center(
                  child: RepaintBoundary(
                    key: lightBoardKey,
                    child: Container(
                      color: const Color(0xFFEAF0F6),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 28,
                        vertical: 24,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _buildPhoneBezel(
                            badge: 'BEFORE',
                            caption: '旧版直通硬切顶栏 + 贴底不透明灰条（浅色）',
                            isDarkBoard: false,
                            child: _LegacyNavAndDockedTabShowcase(
                              isDark: false,
                              scrollController: lightBeforeCtrl,
                            ),
                          ),
                          const SizedBox(width: 36),
                          _buildPhoneBezel(
                            badge: 'AFTER',
                            caption: 'iOS 27 悬浮玻璃顶栏 + 晶透水滴 TabBar（浅色）',
                            isDarkBoard: false,
                            child: _UpgradedNavAndFloatingTabShowcase(
                              brightness: Brightness.light,
                              scrollController: lightAfterCtrl,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(
            tester,
            lightBoardKey,
            '$captureDir/m2b-v2-compare-nav-and-floating-tabbar-light.png',
          );
        }

        // 2. Dark BEFORE | AFTER: Midnight Canvas + Floating Optical Header + Crystal Droplet TabBar
        final darkBoardKey = GlobalKey();
        final darkBeforeCtrl = ScrollController(initialScrollOffset: 68.0);
        final darkAfterCtrl = ScrollController(initialScrollOffset: 96.0);
        addTearDown(darkBeforeCtrl.dispose);
        addTearDown(darkAfterCtrl.dispose);

        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _buildHostTheme(Brightness.dark),
            home: DefaultTextStyle.merge(
              style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
              child: Scaffold(
                backgroundColor: const Color(0xFF0D131D),
                body: Center(
                  child: RepaintBoundary(
                    key: darkBoardKey,
                    child: Container(
                      color: const Color(0xFF0D131D),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 28,
                        vertical: 24,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _buildPhoneBezel(
                            badge: 'BEFORE',
                            caption: '旧版硬编码不透明黑灰顶底条（深色）',
                            isDarkBoard: true,
                            child: _LegacyNavAndDockedTabShowcase(
                              isDark: true,
                              scrollController: darkBeforeCtrl,
                            ),
                          ),
                          const SizedBox(width: 36),
                          _buildPhoneBezel(
                            badge: 'AFTER',
                            caption: 'iOS 27 悬浮晶透顶栏 + 提亮液态透镜 TabBar（深色）',
                            isDarkBoard: true,
                            child: _UpgradedNavAndFloatingTabShowcase(
                              brightness: Brightness.dark,
                              scrollController: darkAfterCtrl,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(
            tester,
            darkBoardKey,
            '$captureDir/m2b-v2-compare-nav-and-floating-tabbar-dark.png',
          );
        }

        // 3. Light + Dark @2x: Frameless Multi-Detent Liquid Glass Sheet + Full iOS 27 Component Suite
        final sheetAndCompKey = GlobalKey();
        final sheetLightCtrl = ScrollController(initialScrollOffset: 76.0);
        final sheetDarkCtrl = ScrollController(initialScrollOffset: 76.0);
        addTearDown(sheetLightCtrl.dispose);
        addTearDown(sheetDarkCtrl.dispose);

        final showcaseEngine = ScriptingEngine(
          files: const {'index.tsx': ''},
          entryFile: 'index.tsx',
          hostBindingsBuilder: (_) => const <String, Object?>{},
        );
        addTearDown(showcaseEngine.dispose);

        await tester.binding.setSurfaceSize(const Size(960, 1940));
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _buildHostTheme(Brightness.dark),
            home: DefaultTextStyle.merge(
              style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
              child: Scaffold(
                backgroundColor: const Color(0xFF131924),
                body: Center(
                  child: RepaintBoundary(
                    key: sheetAndCompKey,
                    child: Container(
                      color: const Color(0xFF131924),
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _buildPhoneBezel(
                                badge: 'SHEET',
                                caption: '无框套框中档位液态玻璃 Sheet + 0.95 景深（浅色）',
                                isDarkBoard: true,
                                child: _UpgradedInteractiveSheetShowcase(
                                  brightness: Brightness.light,
                                  scrollController: sheetLightCtrl,
                                ),
                              ),
                              const SizedBox(width: 32),
                              _buildPhoneBezel(
                                badge: 'SHEET',
                                caption: '无框套框中档位液态玻璃 Sheet + 0.95 景深（深色）',
                                isDarkBoard: true,
                                child: _UpgradedInteractiveSheetShowcase(
                                  brightness: Brightness.dark,
                                  scrollController: sheetDarkCtrl,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 28),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _buildPhoneBezel(
                                badge: 'ALL UI',
                                caption: '全组件 iOS 27 质感总览（浅色）',
                                isDarkBoard: true,
                                child: _AllComponentsPhoneShowcase(
                                  brightness: Brightness.light,
                                  engine: showcaseEngine,
                                ),
                              ),
                              const SizedBox(width: 32),
                              _buildPhoneBezel(
                                badge: 'ALL UI',
                                caption: '全组件 iOS 27 质感总览（深色）',
                                isDarkBoard: true,
                                child: _AllComponentsPhoneShowcase(
                                  brightness: Brightness.dark,
                                  engine: showcaseEngine,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(
            tester,
            sheetAndCompKey,
            '$captureDir/m2b-v2-compare-sheet-and-all-components.png',
          );
        }
      },
    );
  });
}
