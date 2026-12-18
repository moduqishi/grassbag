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
import 'package:grassbag/ui_adapter/scripting_modern_components.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/scripting_style_modifier.dart';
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
  await loadSingle('Georgia', '/System/Library/Fonts/Supplemental/Georgia.ttf');
  await loadSingle('Songti SC', '/System/Library/Fonts/Supplemental/Songti.ttc');
  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle('Hiragino Sans GB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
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

Widget _wrapMiniAppHost({
  required Widget child,
  Brightness brightness = Brightness.light,
  MiniAppThemeConfig? themeConfig,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool disableAnimations = false,
  EdgeInsets safePadding = const EdgeInsets.only(top: 16, bottom: 16),
}) {
  final hostTheme = _buildHostTheme(brightness, highContrast: highContrast);
  final hostTokens = hostTheme.extension<GrassBagTokens>()!;
  final miniTheme = MiniAppThemeResolver.resolve(
    config: themeConfig,
    hostBrightness: brightness,
    hostTokens: hostTokens,
    hostGlassTier: tier,
    highContrast: highContrast,
    reduceTransparency: reduceTransparency,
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

Future<ScriptingEngine> _bootTsxEngine(String tsxSource) async {
  final engine = ScriptingEngine(
    files: {'index.tsx': tsxSource},
    entryFile: 'index.tsx',
    hostBindingsBuilder: (_) => const <String, Object?>{},
    packageId: 'm2d-modern-test',
  );
  await engine.start();
  expect(engine.lastError, isNull);
  expect(engine.activeVNode, isNotNull);
  return engine;
}

/// Atmospheric canvas matching GrassBag's Apple iOS 27 Mini-App background
/// (airy light glass mist / pure neutral midnight slate in dark mode).
class _GalleryCanvasBackdrop extends StatelessWidget {
  const _GalleryCanvasBackdrop({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = MiniAppThemeScope.maybeOf(context)!;
    final isLiquid = theme.preset == MiniAppThemePreset.liquidGlass;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            theme.colors.backgroundTop,
            theme.colors.backgroundBottom,
          ],
        ),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (isLiquid) ...[
            Positioned(
              left: -60,
              top: -40,
              width: 260,
              height: 260,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      theme.colors.glowPrimary.withValues(
                        alpha: theme.isDark ? 0.22 : 0.34,
                      ),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
            Positioned(
              right: -70,
              bottom: 120,
              width: 280,
              height: 280,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      theme.colors.glowSecondary.withValues(
                        alpha: theme.isDark ? 0.16 : 0.28,
                      ),
                      Colors.transparent,
                    ],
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ===========================================================================
  // Group 1: Modern iOS 27 Components Unit & Widget Tests
  // ===========================================================================

  group('ScriptingModernComponents', () {
    testWidgets('<EmptyState> uses frameless GrassBagFramelessEmptyState + 70dp frosted icon badge',
        (tester) async {
      var primaryTapped = 0;
      var secondaryTapped = 0;

      await tester.pumpWidget(
        _wrapMiniAppHost(
          child: ScriptingEmptyState(
            icon: CupertinoIcons.sparkles,
            title: '还没有专注记录',
            subtitle: '开启第一段 25 分钟静心旅程',
            actionLabel: '开始专注',
            onAction: () => primaryTapped++,
            secondaryActionLabel: '浏览模板',
            onSecondaryAction: () => secondaryTapped++,
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(GrassBagFramelessEmptyState), findsOneWidget);
      expect(find.byType(GrassBagFrostedIconBadge), findsOneWidget);
      expect(find.byType(GrassBagNeutralGlassCard), findsNothing);
      final badge =
          tester.widget<GrassBagFrostedIconBadge>(find.byType(GrassBagFrostedIconBadge));
      expect(badge.size, 70.0);

      await tester.tap(find.text('开始专注'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('浏览模板'));
      await tester.pumpAndSettle();
      expect(primaryTapped, 1);
      expect(secondaryTapped, 1);
    });

    testWidgets('<AnimatedNumber> uses tabularFigures, smooth interpolation, and obeys reduceMotion',
        (tester) async {
      expect(
        ScriptingAnimatedNumber.formatValue(12345.67, decimals: 2, grouping: true),
        '12,345.67',
      );
      expect(
        ScriptingAnimatedNumber.formatValue(double.nan, decimals: 1),
        '0.0',
      );

      double current = 100.0;
      bool reduceMotion = false;
      late StateSetter setHostState;

      await tester.pumpWidget(
        StatefulBuilder(
          builder: (ctx, setState) {
            setHostState = setState;
            return _wrapMiniAppHost(
              disableAnimations: reduceMotion,
              child: Center(
                child: ScriptingAnimatedNumber(
                  value: current,
                  prefix: '¥',
                  suffix: ' 元',
                  decimals: 1,
                  durationMs: 400,
                ),
              ),
            );
          },
        ),
      );

      String readAnimatedText() {
        final w = tester.widget<Text>(
          find.byKey(const ValueKey('scripting-animated-number-text')),
        );
        return w.data ?? w.textSpan?.toPlainText() ?? '';
      }

      final textWidget = tester.widget<Text>(
        find.byKey(const ValueKey('scripting-animated-number-text')),
      );
      expect(readAnimatedText(), '¥100.0 元');
      final spans = (textWidget.textSpan as TextSpan?)?.children?.whereType<TextSpan>().toList() ?? [];
      expect(
        spans.any(
          (s) => s.style?.fontFeatures?.contains(const ui.FontFeature.tabularFigures()) ?? false,
        ),
        isTrue,
      );

      // Animate to 200.0
      setHostState(() => current = 200.0);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final midText = readAnimatedText();
      expect(midText, isNot('¥100.0 元'));
      expect(midText, isNot('¥200.0 元'));

      await tester.pumpAndSettle();
      expect(readAnimatedText(), '¥200.0 元');

      // With reduceMotion=true, jumps directly without intermediate frames
      setHostState(() {
        reduceMotion = true;
        current = 550.5;
      });
      await tester.pump();
      expect(readAnimatedText(), '¥550.5 元');
    });

    test('ScriptingReorderableList.normalizeReorderIndex handles edge cases safely', () {
      // Moving down: Flutter reports rawNewIndex = target + 1
      expect(
        ScriptingReorderableList.normalizeReorderIndex(0, 2, 3),
        (oldIndex: 0, newIndex: 1),
      );
      expect(
        ScriptingReorderableList.normalizeReorderIndex(0, 3, 3),
        (oldIndex: 0, newIndex: 2),
      );
      // Moving up: Flutter reports exact target index
      expect(
        ScriptingReorderableList.normalizeReorderIndex(2, 0, 3),
        (oldIndex: 2, newIndex: 0),
      );
      // No-op & out of bounds
      expect(ScriptingReorderableList.normalizeReorderIndex(1, 1, 3), isNull);
      expect(ScriptingReorderableList.normalizeReorderIndex(1, 2, 3), isNull);
      expect(ScriptingReorderableList.normalizeReorderIndex(-1, 1, 3), isNull);
      expect(ScriptingReorderableList.normalizeReorderIndex(0, 1, 1), isNull);
    });

    testWidgets('<ReorderableList> renders drag handles and invokes normalized onReorder on drag',
        (tester) async {
      (int, int)? reordered;

      await tester.pumpWidget(
        _wrapMiniAppHost(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: ScriptingReorderableList(
              items: const [
                ScriptingReorderableItem(itemKey: 'a', child: Text('第一项')),
                ScriptingReorderableItem(itemKey: 'b', child: Text('第二项')),
                ScriptingReorderableItem(itemKey: 'c', child: Text('第三项')),
              ],
              onReorder: (oldIdx, newIdx) => reordered = (oldIdx, newIdx),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('scripting-reorder-handle-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('scripting-reorder-handle-2')), findsOneWidget);

      final handle0 = tester.getCenter(find.byKey(const ValueKey('scripting-reorder-handle-0')));
      final handle2 = tester.getCenter(find.byKey(const ValueKey('scripting-reorder-handle-2')));
      final gesture = await tester.startGesture(handle0);
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.moveTo(Offset(handle0.dx, handle2.dy + 20));
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.up();
      await tester.pumpAndSettle();

      expect(reordered, isNotNull);
      expect(reordered!.$1, 0);
      expect(reordered!.$2, greaterThanOrEqualTo(1));
    });

    testWidgets('<FloatingActionBar> uses real GrassBagGlass in liquidGlass and degrades cleanly in highContrast',
        (tester) async {
      var primaryHits = 0;
      var secondaryHits = 0;
      var iconHits = 0;

      await tester.pumpWidget(
        _wrapMiniAppHost(
          child: Center(
            child: ScriptingFloatingActionBar(
              leadingText: '已选 2 项',
              secondaryLabel: '归档',
              onSecondary: () => secondaryHits++,
              primaryLabel: '立即完成',
              primaryIcon: CupertinoIcons.check_mark,
              onPrimary: () => primaryHits++,
              actions: [
                ScriptingFloatingBarAction(
                  icon: CupertinoIcons.share,
                  onTap: () => iconHits++,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(GrassBagGlass), findsOneWidget);
      await tester.tap(find.text('立即完成'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('归档'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.share));
      await tester.pumpAndSettle();
      expect(primaryHits, 1);
      expect(secondaryHits, 1);
      expect(iconHits, 1);

      // High Contrast degrades cleanly to solid (0 GrassBagGlass / BackdropFilter)
      await tester.pumpWidget(
        _wrapMiniAppHost(
          highContrast: true,
          child: Center(
            child: ScriptingFloatingActionBar(
              primaryLabel: '完成',
              onPrimary: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(GrassBagGlass), findsNothing);
      expect(find.byType(BackdropFilter), findsNothing);
    });

    testWidgets('<MediaCard> & <AudioPlayerBar> render cleanly across all 5 theme presets & interactive controls',
        (tester) async {
      expect(ScriptingAudioPlayerBar.formatDuration(0), '00:00');
      expect(ScriptingAudioPlayerBar.formatDuration(-3), '00:00');
      expect(ScriptingAudioPlayerBar.formatDuration(102), '01:42');
      expect(ScriptingAudioPlayerBar.formatDuration(3661), '1:01:01');

      var cardTapped = 0;
      var playToggled = 0;
      double? soughtValue;
      var prevHits = 0;
      var nextHits = 0;

      for (final preset in MiniAppThemePreset.values) {
        await tester.pumpWidget(
          _wrapMiniAppHost(
            themeConfig: MiniAppThemeConfig(preset: preset),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  ScriptingMediaCard(
                    eyebrow: preset.label,
                    title: '山谷晨雾声景',
                    subtitle: '自然环境白噪音',
                    badge: '精选',
                    duration: '12:30',
                    meta: '澄息工作室',
                    progress: 0.45,
                    playable: true,
                    onTap: () => cardTapped++,
                  ),
                  const SizedBox(height: 12),
                  ScriptingMediaCard(
                    title: '紧凑横排卡片',
                    subtitle: '单行副标题',
                    compact: true,
                    playable: true,
                    progress: 0.72,
                  ),
                  const SizedBox(height: 12),
                  ScriptingAudioPlayerBar(
                    title: '深林微雨',
                    subtitle: '澄息音频',
                    isPlaying: false,
                    currentSeconds: 95,
                    durationSeconds: 300,
                    onTogglePlay: () => playToggled++,
                    onSeek: (v) => soughtValue = v,
                    onPrevious: () => prevHits++,
                    onNext: () => nextHits++,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      await tester.ensureVisible(find.text('山谷晨雾声景'));
      await tester.tap(find.text('山谷晨雾声景'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('scripting-audio-play-toggle')),
      );
      await tester.tap(find.byKey(const ValueKey('scripting-audio-play-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('scripting-audio-prev')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('scripting-audio-next')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('scripting-audio-scrubber')),
      );
      await tester.tap(find.byKey(const ValueKey('scripting-audio-scrubber')));
      await tester.pumpAndSettle();

      expect(cardTapped, 1);
      expect(playToggled, 1);
      expect(prevHits, 1);
      expect(nextHits, 1);
      expect(soughtValue, isNotNull);

      // Verify zero-horizontal-inset alignment: AudioPlayerBar scrubber left/right edges
      // match the current/duration timestamp edges pixel-for-pixel!
      final scrubberRect =
          tester.getRect(find.byKey(const ValueKey('scripting-audio-scrubber')));
      final startTimeRect = tester.getRect(find.text('01:35'));
      final endTimeRect = tester.getRect(find.text('05:00'));
      expect((scrubberRect.left - startTimeRect.left).abs(), lessThanOrEqualTo(0.5));
      expect((scrubberRect.right - endTimeRect.right).abs(), lessThanOrEqualTo(0.5));
    });

    testWidgets('<ToastBanner> renders all 4 semantic tones, handles visibility & actions',
        (tester) async {
      var actionHits = 0;
      var dismissHits = 0;

      await tester.pumpWidget(
        _wrapMiniAppHost(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ScriptingToastBanner(message: '普通提示', tone: ScriptingToastTone.info),
              ScriptingToastBanner(
                message: '已保存',
                subtitle: '本地与云端均已同步',
                tone: ScriptingToastTone.success,
                actionLabel: '撤销',
                onAction: () => actionHits++,
                dismissible: true,
                onDismiss: () => dismissHits++,
              ),
              const ScriptingToastBanner(message: '电量较低', tone: ScriptingToastTone.warning),
              const ScriptingToastBanner(message: '同步失败', tone: ScriptingToastTone.error),
              const ScriptingToastBanner(
                message: '不应渲染',
                visible: false,
              ),
            ],
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('scripting-toast-dot-info')), findsOneWidget);
      expect(find.byKey(const ValueKey('scripting-toast-dot-success')), findsOneWidget);
      expect(find.byKey(const ValueKey('scripting-toast-dot-warning')), findsOneWidget);
      expect(find.byKey(const ValueKey('scripting-toast-dot-error')), findsOneWidget);
      expect(find.text('不应渲染'), findsNothing);

      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.xmark));
      await tester.pumpAndSettle();
      expect(actionHits, 1);
      expect(dismissHits, 1);
    });

    testWidgets('<Skeleton> renders all variants softly and halts animation under reduceMotion',
        (tester) async {
      await tester.pumpWidget(
        _wrapMiniAppHost(
          disableAnimations: true,
          child: const Padding(
            padding: EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ScriptingSkeleton(variant: ScriptingSkeletonVariant.rect, height: 32),
                SizedBox(height: 10),
                ScriptingSkeleton(variant: ScriptingSkeletonVariant.text, lines: 3),
                SizedBox(height: 10),
                ScriptingSkeleton(variant: ScriptingSkeletonVariant.circle, width: 44),
                SizedBox(height: 10),
                ScriptingSkeleton(variant: ScriptingSkeletonVariant.card),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('scripting-skeleton-rect')), findsOneWidget);
      expect(find.byKey(const ValueKey('scripting-skeleton-text')), findsOneWidget);
      expect(find.byKey(const ValueKey('scripting-skeleton-circle')), findsOneWidget);
      expect(find.byKey(const ValueKey('scripting-skeleton-card')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  // ===========================================================================
  // Group 2: Unified style={{ ... }} Override Pipeline & Clamping Safety
  // ===========================================================================

  group('ScriptingStyleModifier', () {
    testWidgets('parses & safely clamps all whitelisted properties and survives malformed inputs',
        (tester) async {
      late ScriptingStyleSpec? validSpec;
      late ScriptingStyleSpec? fuzzSpec;
      late ScriptingStyleSpec? nonMapSpec;

      await tester.pumpWidget(
        _wrapMiniAppHost(
          child: Builder(
            builder: (ctx) {
              final iosStyle = GrassBagIos27Style.of(ctx);
              final tokens = GrassBagTokens.of(ctx);

              validSpec = ScriptingStyleModifier.parse(
                {
                  'padding': 12,
                  'paddingHorizontal': 18,
                  'paddingVertical': 10,
                  'margin': {'top': 6, 'bottom': 14, 'left': 8, 'right': 8},
                  'width': 220,
                  'height': 96,
                  'minWidth': 100,
                  'maxWidth': 320,
                  'minHeight': 40,
                  'maxHeight': 180,
                  'borderRadius': 20,
                  'backgroundColor': '#1F7A6E',
                  'borderColor': 'primary',
                  'borderWidth': 1.5,
                  'opacity': 0.92,
                  'elevation': 8,
                  'surfaceStyle': 'glass',
                  'glassBlur': 24,
                  'glassOpacity': 0.72,
                  'alignment': 'center',
                  'aspectRatio': 1.5,
                },
                iosStyle: iosStyle,
                tokens: tokens,
              );

              // Malformed / adversarial / out-of-range inputs
              fuzzSpec = ScriptingStyleModifier.parse(
                {
                  'padding': double.nan,
                  'paddingHorizontal': -30,
                  'margin': double.infinity,
                  'width': -100,
                  'height': double.negativeInfinity,
                  'minWidth': 300,
                  'maxWidth': 120, // inverted min > max must clamp cleanly!
                  'borderRadius': -99,
                  'backgroundColor': 'not-a-valid-color-!!!',
                  'borderColor': 12345,
                  'borderWidth': 999,
                  'opacity': 5.0,
                  'elevation': -12,
                  'surfaceStyle': 'frosted',
                  'glassBlur': 120, // clamps to 40
                  'glassOpacity': 4.2, // clamps to 1.0
                  'shadow': {'blurRadius': double.nan, 'color': '#000000'},
                  'aspectRatio': -2,
                  'fontSize': 'bad',
                },
                iosStyle: iosStyle,
                tokens: tokens,
              );

              nonMapSpec = ScriptingStyleModifier.parse(
                'menu',
                iosStyle: iosStyle,
                tokens: tokens,
              );

              return ScriptingStyleModifier.apply(
                ctx,
                child: const Text('样式安全测试'),
                rawStyle: {
                  'surfaceStyle': 'glass',
                  'glassBlur': 99,
                  'glassOpacity': 0.65,
                  'borderRadius': -10,
                  'minWidth': 200,
                  'maxWidth': 80,
                  'paddingHorizontal': 14,
                  'paddingVertical': 10,
                  'elevation': 6,
                },
                tier: GrassBagGlassTier.liquid,
              );
            },
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      expect(validSpec, isNotNull);
      expect(validSpec!.padding, const EdgeInsets.symmetric(horizontal: 18, vertical: 10));
      expect(validSpec!.margin, const EdgeInsets.fromLTRB(8, 6, 8, 14));
      expect(validSpec!.width, 220);
      expect(validSpec!.height, 96);
      expect(validSpec!.borderRadius, BorderRadius.circular(20));
      expect(validSpec!.borderWidth, 1.5);
      expect(validSpec!.opacity, 0.92);
      expect(validSpec!.elevation, 8);
      expect(validSpec!.surfaceStyle, ScriptingStyleSurfaceMode.glass);
      expect(validSpec!.glassBlur, 24);
      expect(validSpec!.glassOpacity, 0.72);
      expect(validSpec!.alignment, Alignment.center);
      expect(validSpec!.aspectRatio, 1.5);

      expect(fuzzSpec, isNotNull);
      expect(fuzzSpec!.width, isNull);
      expect(fuzzSpec!.height, isNull);
      expect(fuzzSpec!.minWidth, 300);
      expect(fuzzSpec!.maxWidth, 300); // auto-corrected >= minWidth
      expect(fuzzSpec!.borderRadius, BorderRadius.circular(0));
      expect(fuzzSpec!.borderWidth, ScriptingStyleModifier.kMaxBorderWidth);
      expect(fuzzSpec!.opacity, 1.0);
      expect(fuzzSpec!.elevation, 0.0);
      expect(fuzzSpec!.glassBlur, ScriptingStyleModifier.kMaxGlassBlur);
      expect(fuzzSpec!.glassOpacity, ScriptingStyleModifier.kMaxGlassOpacity);
      expect(fuzzSpec!.aspectRatio, isNull);

      expect(nonMapSpec, isNull);
      expect(find.byType(GrassBagGlass), findsOneWidget);
    });

    testWidgets('degrades surfaceStyle: glass to solid when highContrast or solid tier is active',
        (tester) async {
      await tester.pumpWidget(
        _wrapMiniAppHost(
          tier: GrassBagGlassTier.solid,
          child: Builder(
            builder: (ctx) => ScriptingStyleModifier.apply(
              ctx,
              child: const Text('实色降级'),
              rawStyle: const {
                'surfaceStyle': 'glass',
                'glassBlur': 24,
                'glassOpacity': 0.6,
                'borderRadius': 16,
                'padding': 12,
              },
              tier: GrassBagGlassTier.solid,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(GrassBagGlass), findsNothing);
      expect(find.byType(BackdropFilter), findsNothing);
      expect(find.text('实色降级'), findsOneWidget);
    });
  });

  // ===========================================================================
  // Group 3: End-to-End TSX -> ScriptingEngine -> ScriptingVNodeRenderer
  // ===========================================================================

  group('TSX Integration via ScriptingVNodeRenderer', () {
    testWidgets('renders all M2-D components, style={{ ... }}, and horizontal ScrollView GrassBagEdgeFadeMask',
        (tester) async {
      const tsx = '''
import {
  VStack, HStack, ScrollView, Text, Button, HeroCard,
  ToastBanner, AnimatedNumber, MediaCard, AudioPlayerBar,
  ReorderableList, EmptyState, Skeleton, FloatingActionBar,
  useState
} from "scripting";

export default function App() {
  const [count, setCount] = useState(42);
  const [playing, setPlaying] = useState(false);
  const [items, setItems] = useState(["晨间冥想", "深度阅读", "晚间复盘"]);
  const [status, setStatus] = useState("就绪");

  return (
    <ScrollView spacing={12}>
      <ToastBanner message={status} tone="success" />
      <HeroCard title="澄息工作台" subtitle="现代组件集成测试" icon="sparkles" badge="v2" />
      <VStack style={{
        surfaceStyle: "glass",
        glassBlur: 20,
        glassOpacity: 0.7,
        borderRadius: 18,
        paddingHorizontal: 14,
        paddingVertical: 12,
        elevation: 6
      }}>
        <AnimatedNumber value={count} prefix="专注 " suffix=" 分钟" decimals={0} />
      </VStack>
      <ScrollView axes="horizontal" spacing={8}>
        <Text style={{ paddingHorizontal: 12, paddingVertical: 6, borderRadius: 999, backgroundColor: "surfaceSolid" }}>全部标签</Text>
        <Text style={{ paddingHorizontal: 12, paddingVertical: 6, borderRadius: 999, backgroundColor: "surfaceSolid" }}>呼吸引导</Text>
        <Text style={{ paddingHorizontal: 12, paddingVertical: 6, borderRadius: 999, backgroundColor: "surfaceSolid" }}>自然白噪音</Text>
        <Text style={{ paddingHorizontal: 12, paddingVertical: 6, borderRadius: 999, backgroundColor: "surfaceSolid" }}>睡眠故事</Text>
      </ScrollView>
      <MediaCard
        eyebrow="今日推荐"
        title="松林微雨"
        subtitle="立体声自然环境录音"
        badge="精选"
        duration="10:00"
        progress={0.5}
        playable={true}
        isPlaying={playing}
        onPlay={() => setPlaying(!playing)}
      />
      <AudioPlayerBar
        title="松林微雨"
        subtitle="澄息声景"
        isPlaying={playing}
        currentSeconds={120}
        durationSeconds={600}
        onTogglePlay={() => {
          setPlaying(!playing);
          setStatus(playing ? "已暂停" : "播放中");
        }}
      />
      <ReorderableList onReorder={(o, n) => {
        const next = [...items];
        const [moved] = next.splice(o, 1);
        next.splice(n, 0, moved);
        setItems(next);
      }}>
        {items.map((label, i) => <Text key={label}>{label}</Text>)}
      </ReorderableList>
      <Skeleton variant="text" lines={2} />
      <EmptyState icon="tray" title="草稿箱为空" subtitle="随时记录灵光一闪" />
      <FloatingActionBar
        leadingText="快捷操作"
        primaryLabel="加 10 分钟"
        onPrimary={() => setCount(count + 10)}
      />
    </ScrollView>
  );
}
''';

      final engine = await _bootTsxEngine(tsx);
      addTearDown(engine.dispose);
      tester.view.physicalSize = const Size(390, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrapMiniAppHost(
          disableAnimations: true,
          child: AnimatedBuilder(
            animation: engine,
            builder: (ctx, _) => ScriptingVNodeRenderer(
              node: engine.renderResolvedTree()!,
              engine: engine,
              tier: GrassBagGlassTier.liquid,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(ScriptingToastBanner), findsOneWidget);
      expect(find.byType(ScriptingAnimatedNumber), findsOneWidget);
      expect(find.byType(ScriptingMediaCard), findsOneWidget);
      expect(find.byType(ScriptingAudioPlayerBar), findsOneWidget);
      expect(find.byType(ScriptingReorderableList), findsOneWidget);
      expect(find.byType(ScriptingSkeleton), findsOneWidget);
      expect(find.byType(ScriptingEmptyState), findsOneWidget);
      expect(find.byType(ScriptingFloatingActionBar), findsOneWidget);
      expect(find.byType(GrassBagEdgeFadeMask), findsOneWidget);
      expect(find.text('专注 42 分钟'), findsOneWidget);

      // Tap AudioPlayerBar play toggle -> state updates reactively
      await tester.ensureVisible(
        find.byKey(const ValueKey('scripting-audio-play-toggle')),
      );
      await tester.tap(find.byKey(const ValueKey('scripting-audio-play-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('播放中'), findsOneWidget);

      // Tap FloatingActionBar primary CTA -> AnimatedNumber updates reactively
      await tester.ensureVisible(find.text('加 10 分钟'));
      await tester.tap(find.text('加 10 分钟'));
      await tester.pumpAndSettle();
      expect(find.text('专注 52 分钟'), findsOneWidget);
    });
  });

  // ===========================================================================
  // Group 4: 2x Real macOS Font Visual Gallery Capture (Scratch Only)
  // ===========================================================================

  group('M2-D 2x Visual Gallery Renders', () {
    final galleryDir = Platform.environment['GB_M2D_GALLERY_DIR'];
    final shouldCapture = galleryDir != null && galleryDir.trim().isNotEmpty;

    Widget buildMobileGalleryShowcase() {
      return Builder(
        builder: (ctx) {
          final style = GrassBagIos27Style.of(ctx);
          return _GalleryCanvasBackdrop(
            child: Stack(
              fit: StackFit.expand,
              children: [
                SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 96),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // 1. Top ToastBanner
                      ScriptingToastBanner(
                        message: '已同步 12 条冥想笔记',
                        tone: ScriptingToastTone.success,
                        actionLabel: '撤销',
                        onAction: () {},
                      ),
                      const SizedBox(height: 12),

                      // 2. AnimatedNumber + Skeleton breathing preview row
                      Row(
                        children: [
                          Expanded(
                            flex: 6,
                            child: GrassBagNeutralGlassCard(
                              borderRadius: style.scaleRadius(18.0),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 12,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '本月静心时长',
                                    style: style.textStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                      color: style.textMuted,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  const ScriptingAnimatedNumber(
                                    value: 1284.5,
                                    suffix: ' 分钟',
                                    decimals: 1,
                                    grouping: true,
                                    fontSize: 22.0,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            flex: 4,
                            child: GrassBagNeutralGlassCard(
                              borderRadius: style.scaleRadius(18.0),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 12,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '轻磨砂占位',
                                    style: style.textStyle(
                                      fontSize: 11.0,
                                      fontWeight: FontWeight.w500,
                                      color: style.textMuted,
                                    ),
                                  ),
                                  const SizedBox(height: 7),
                                  const ScriptingSkeleton(
                                    variant: ScriptingSkeletonVariant.text,
                                    lines: 2,
                                    height: 10,
                                    spacing: 6,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),

                      // 3. MediaCard (compact horizontal for balanced 844pt gallery composition)
                      ScriptingMediaCard(
                        eyebrow: '澄息精选 · 空间声景',
                        title: '松林雨夜与 4-7-8 呼吸引导',
                        subtitle: '柔和自然雨声采样 · 10 分钟静心节律',
                        meta: '澄息声音实验室 · 14:20',
                        icon: CupertinoIcons.cloud_rain_fill,
                        progress: 0.62,
                        compact: true,
                        playable: true,
                        isPlaying: true,
                        onPlay: () {},
                      ),
                      const SizedBox(height: 11),

                      // 4. AudioPlayerBar
                      ScriptingAudioPlayerBar(
                        title: '深林微雨 · 第三乐章',
                        subtitle: '澄息声景工作室',
                        icon: CupertinoIcons.waveform,
                        isPlaying: true,
                        currentSeconds: 254,
                        durationSeconds: 860,
                        onTogglePlay: () {},
                        onPrevious: () {},
                        onNext: () {},
                        onSeek: (_) {},
                      ),
                      const SizedBox(height: 11),

                      // 5. ReorderableList
                      ScriptingReorderableList(
                        spacing: 8,
                        items: [
                          ScriptingReorderableItem(
                            itemKey: 't1',
                            child: Row(
                              children: [
                                const GrassBagFrostedIconBadge(
                                  icon: CupertinoIcons.sun_max_fill,
                                  size: 32,
                                  iconSize: 16,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '晨间深呼吸 10 分钟',
                                        style: style.textStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          color: style.text,
                                        ),
                                      ),
                                      Text(
                                        '长按或拖动手柄调整顺序',
                                        style: style.textStyle(
                                          fontSize: 11.5,
                                          color: style.textMuted,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          ScriptingReorderableItem(
                            itemKey: 't2',
                            child: Row(
                              children: [
                                GrassBagFrostedIconBadge(
                                  icon: CupertinoIcons.book_fill,
                                  accent: style.ok,
                                  size: 32,
                                  iconSize: 16,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '午后拾页阅读 25 分钟',
                                        style: style.textStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          color: style.text,
                                        ),
                                      ),
                                      Text(
                                        '已完成 2 / 3 章节摘要',
                                        style: style.textStyle(
                                          fontSize: 11.5,
                                          color: style.textMuted,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        onReorder: (_, __) {},
                      ),
                      const SizedBox(height: 10),

                      // 6. Frameless EmptyState (fully legible above floating bar)
                      const ScriptingEmptyState(
                        icon: CupertinoIcons.sparkles,
                        title: '暂无更多待整理灵感',
                        subtitle: '轻触底部悬浮胶囊立即新建一条卡片',
                        padding: EdgeInsets.symmetric(
                          horizontal: 20,
                          vertical: 14,
                        ),
                      ),
                      const SizedBox(height: 8),

                      // 7. Lower-fold atmospheric media strip peeking directly beneath FloatingActionBar so real BackdropFilter translucency is visibly refracted
                      const SizedBox(height: 6),
                      Container(
                        height: 64,
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        decoration: ShapeDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.centerLeft,
                            end: Alignment.centerRight,
                            colors: [
                              style.primary.withValues(alpha: style.isDark ? 0.34 : 0.24),
                              style.ok.withValues(alpha: style.isDark ? 0.28 : 0.20),
                              style.warn.withValues(alpha: style.isDark ? 0.26 : 0.18),
                            ],
                          ),
                          shape: RoundedSuperellipseBorder(
                            borderRadius: BorderRadius.circular(
                              style.scaleRadius(20.0),
                            ),
                            side: BorderSide(
                              color: style.border,
                              width: style.borderWidth,
                            ),
                          ),
                        ),
                        child: Row(
                          children: [
                            GrassBagFrostedIconBadge(
                              icon: CupertinoIcons.moon_stars_fill,
                              accent: style.primary,
                              size: 38,
                              iconSize: 18,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                '晚间舒缓声景 · 极光呼吸律动',
                                style: style.textStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: style.text,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

                // 7. Bottom FloatingActionBar with real BackdropFilter refraction over the lower-fold card
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: 24,
                  child: ScriptingFloatingActionBar(
                    leadingText: '2 项进行中',
                    secondaryLabel: '筛选',
                    onSecondary: () {},
                    primaryLabel: '新建记录',
                    primaryIcon: CupertinoIcons.plus,
                    onPrimary: () {},
                  ),
                ),
              ],
            ),
          );
        },
      );
    }

    testWidgets(
      'captures m2d-modern-components-light.png (390x844 @2x)',
      (tester) async {
        if (shouldCapture) {
          await tester.runAsync(_loadRealMacOsFontsIfPresent);
        }
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundaryKey,
            child: _wrapMiniAppHost(
              brightness: Brightness.light,
              disableAnimations: true,
              safePadding: const EdgeInsets.only(top: 12, bottom: 12),
              child: buildMobileGalleryShowcase(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        if (shouldCapture) {
          await _captureBoundaryPng(
            tester,
            boundaryKey,
            '$galleryDir/m2d-modern-components-light.png',
          );
        }
      },
    );

    testWidgets(
      'captures m2d-modern-components-dark.png (390x844 @2x)',
      (tester) async {
        if (shouldCapture) {
          await tester.runAsync(_loadRealMacOsFontsIfPresent);
        }
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundaryKey,
            child: _wrapMiniAppHost(
              brightness: Brightness.dark,
              disableAnimations: true,
              safePadding: const EdgeInsets.only(top: 12, bottom: 12),
              child: buildMobileGalleryShowcase(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        if (shouldCapture) {
          await _captureBoundaryPng(
            tester,
            boundaryKey,
            '$galleryDir/m2d-modern-components-dark.png',
          );
        }
      },
    );

    testWidgets(
      'captures m2d-style-override-and-presets.png (liquidGlass / editorial / minimalFlat + style + EdgeFade)',
      (tester) async {
        if (shouldCapture) {
          await tester.runAsync(_loadRealMacOsFontsIfPresent);
        }
        tester.view.physicalSize = const Size(1170, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final hostTheme = _buildHostTheme(Brightness.light);
        final hostTokens = hostTheme.extension<GrassBagTokens>()!;

        Widget buildPresetColumn({
          required MiniAppThemePreset preset,
          required String heading,
          required String subheading,
          String? accentHex,
        }) {
          final resolved = MiniAppThemeResolver.resolve(
            config: MiniAppThemeConfig(
              preset: preset,
              accentColor: accentHex,
            ),
            hostBrightness: Brightness.light,
            hostTokens: hostTokens,
            hostGlassTier: GrassBagGlassTier.liquid,
            reduceMotion: true,
          );

          return Expanded(
            child: MiniAppThemeScope(
              theme: resolved,
              child: Builder(
                builder: (ctx) {
                  final style = GrassBagIos27Style.of(ctx);
                  final chips = [
                    '精选合集',
                    '呼吸引导',
                    '自然白噪音',
                    '睡眠故事',
                    '深度专注',
                    '轻音乐',
                  ];
                  return ClipRSuperellipse(
                    borderRadius: BorderRadius.circular(24),
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        shape: RoundedSuperellipseBorder(
                          borderRadius: BorderRadius.circular(24),
                          side: BorderSide(
                            color: resolved.colors.borderStrong.withValues(alpha: 0.45),
                            width: 0.75,
                          ),
                        ),
                      ),
                      child: _GalleryCanvasBackdrop(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          heading,
                                          style: style.textStyle(
                                            fontSize: 18.0,
                                            fontWeight: FontWeight.w700,
                                            letterSpacing: -0.3,
                                            color: style.text,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          subheading,
                                          style: style.textStyle(
                                            fontSize: 12.0,
                                            color: style.textSecondary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 4,
                                    ),
                                    decoration: ShapeDecoration(
                                      color: style.primarySoft,
                                      shape: const StadiumBorder(),
                                    ),
                                    child: Text(
                                      preset.name,
                                      style: style.textStyle(
                                        fontSize: 11.0,
                                        fontWeight: FontWeight.w600,
                                        color: style.primary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 14),

                              // Horizontal ScrollView with pure-Alpha GrassBagEdgeFadeMask
                              Text(
                                '横向 ScrollView · 纯 Alpha 边缘渐隐',
                                style: style.textStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: style.textMuted,
                                ),
                              ),
                              const SizedBox(height: 7),
                              GrassBagEdgeFadeMask(
                                fadeStart: false,
                                fadeEnd: true,
                                fadeWidth: 34.0,
                                child: SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  child: Row(
                                    children: [
                                      for (var i = 0; i < chips.length; i++) ...[
                                        if (i > 0) const SizedBox(width: 8),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 12,
                                            vertical: 7,
                                          ),
                                          decoration: ShapeDecoration(
                                            color: i == 0
                                                ? style.primary
                                                : style.surface,
                                            shape: RoundedSuperellipseBorder(
                                              borderRadius: BorderRadius.circular(
                                                style.controlRadius(),
                                              ),
                                              side: BorderSide(
                                                color: i == 0
                                                    ? Colors.transparent
                                                    : style.border,
                                                width: style.borderWidth,
                                              ),
                                            ),
                                          ),
                                          child: Text(
                                            chips[i],
                                            style: style.textStyle(
                                              fontSize: 12.2,
                                              fontWeight: FontWeight.w600,
                                              color: i == 0
                                                  ? style.onPrimary
                                                  : style.text,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(height: 14),

                              // Compact MediaCard adapting to preset
                              ScriptingMediaCard(
                                eyebrow: '预设自适应组件',
                                title: '拾页 · 慢读与摘录卡片',
                                subtitle: '圆角、边框与字体族随预设自动切换',
                                icon: CupertinoIcons.book_fill,
                                compact: true,
                                playable: true,
                                progress: 0.68,
                              ),
                              const SizedBox(height: 12),

                              // AudioPlayerBar adapting to preset
                              ScriptingAudioPlayerBar(
                                title: '午后书房轻雨声',
                                subtitle: '390pt 自适应播放条',
                                isPlaying: preset == MiniAppThemePreset.liquidGlass,
                                currentSeconds: 185,
                                durationSeconds: 540,
                                onTogglePlay: () {},
                                onSeek: (_) {},
                              ),
                              const SizedBox(height: 14),

                              // style={{ ... }} local override demos
                              Text(
                                'style={{ ... }} 安全覆写实测',
                                style: style.textStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: style.textMuted,
                                ),
                              ),
                              const SizedBox(height: 8),
                              // Override 1: Glass surfaceStyle + blur + opacity over tinted ribbon
                              Stack(
                                clipBehavior: Clip.none,
                                children: [
                                  Positioned.fill(
                                    child: ClipRSuperellipse(
                                      borderRadius: BorderRadius.circular(18),
                                      child: Stack(
                                        children: [
                                          Positioned(
                                            left: -12,
                                            top: -12,
                                            width: 96,
                                            height: 96,
                                            child: DecoratedBox(
                                              decoration: BoxDecoration(
                                                shape: BoxShape.circle,
                                                color: style.primary.withValues(
                                                  alpha: 0.36,
                                                ),
                                              ),
                                            ),
                                          ),
                                          Positioned(
                                            right: 16,
                                            bottom: -18,
                                            width: 84,
                                            height: 84,
                                            child: DecoratedBox(
                                              decoration: BoxDecoration(
                                                shape: BoxShape.circle,
                                                color: style.ok.withValues(
                                                  alpha: 0.30,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  ScriptingStyleModifier.apply(
                                    ctx,
                                    tier: GrassBagGlassTier.liquid,
                                    rawStyle: const {
                                      'surfaceStyle': 'glass',
                                      'glassBlur': 22,
                                      'glassOpacity': 0.58,
                                      'borderRadius': 18,
                                      'paddingHorizontal': 14,
                                      'paddingVertical': 12,
                                      'elevation': 5,
                                    },
                                    child: Row(
                                      children: [
                                        const GrassBagFrostedIconBadge(
                                          icon: CupertinoIcons.slider_horizontal_3,
                                          size: 34,
                                          iconSize: 16,
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                'surfaceStyle: "glass"',
                                                style: style.textStyle(
                                                  fontSize: 13.0,
                                                  fontWeight: FontWeight.w600,
                                                  color: style.text,
                                                ),
                                              ),
                                              Text(
                                                'glassBlur: 22 · glassOpacity: 0.58',
                                                style: style.textStyle(
                                                  fontSize: 11.2,
                                                  color: style.textSecondary,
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
                              const SizedBox(height: 10),

                              // Override 2: Custom semantic background + border + radius + elevation
                              ScriptingStyleModifier.apply(
                                ctx,
                                tier: GrassBagGlassTier.liquid,
                                rawStyle: const {
                                  'surfaceStyle': 'solid',
                                  'backgroundColor': 'primarySoft',
                                  'borderColor': 'primary',
                                  'borderWidth': 1.0,
                                  'borderRadius': 14,
                                  'paddingHorizontal': 14,
                                  'paddingVertical': 11,
                                  'elevation': 4,
                                },
                                child: Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            '局部语义 Token 覆写',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: style.textStyle(
                                              fontSize: 13.0,
                                              fontWeight: FontWeight.w600,
                                              color: style.text,
                                            ),
                                          ),
                                          Text(
                                            'borderRadius: 14 · elevation: 4',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: style.textStyle(
                                              fontSize: 11.2,
                                              color: style.textSecondary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    ScriptingAnimatedNumber(
                                      value: 98.4,
                                      suffix: '%',
                                      decimals: 1,
                                      fontSize: 18.0,
                                      color: style.primary,
                                    ),
                                  ],
                                ),
                              ),
                              const Spacer(),
                              ScriptingFloatingActionBar(
                                secondaryLabel: '重置',
                                onSecondary: () {},
                                primaryLabel: '应用预设',
                                onPrimary: () {},
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          );
        }

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundaryKey,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: hostTheme,
              home: DefaultTextStyle.merge(
                style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
                child: GrassBagGlassTierScope(
                  tier: GrassBagGlassTier.liquid,
                  child: GrassBagUiAdapterScope(
                    backend: FlutterImpellerUiBackend.instance,
                    child: Scaffold(
                      backgroundColor: hostTokens.bgSolid,
                      body: Padding(
                        padding: const EdgeInsets.all(18),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            buildPresetColumn(
                              preset: MiniAppThemePreset.liquidGlass,
                              heading: '液态玻璃',
                              subheading: '默认 iOS 27 通透微磨砂与胶囊控件',
                            ),
                            const SizedBox(width: 14),
                            buildPresetColumn(
                              preset: MiniAppThemePreset.editorial,
                              heading: '杂志暖纸',
                              subheading: '暖米纸感底色 · 人文衬线与克制圆角',
                              accentHex: '#B85D3B',
                            ),
                            const SizedBox(width: 14),
                            buildPresetColumn(
                              preset: MiniAppThemePreset.minimalFlat,
                              heading: '极简平面',
                              subheading: '建筑级 0.5px 细线描边 · 零玻璃模糊',
                              accentHex: '#334155',
                            ),
                          ],
                        ),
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

        if (shouldCapture) {
          await _captureBoundaryPng(
            tester,
            boundaryKey,
            '$galleryDir/m2d-style-override-and-presets.png',
          );
        }
      },
    );
  });
}
