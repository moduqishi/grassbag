import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/detail/session_detail_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;
const List<String> _kFallbackFamilies = ['HiraginoSansGB', 'ArialUnicode'];

const String _kSampleUnifiedDiff = '''diff --git a/app/lib/ui/detail/session_detail_page.dart b/app/lib/ui/detail/session_detail_page.dart
index 1f2a3b4..9c8d7e6 100644
--- a/app/lib/ui/detail/session_detail_page.dart
+++ b/app/lib/ui/detail/session_detail_page.dart
@@ -42,8 +42,10 @@ Widget build(BuildContext context)
   final t = GrassBagTokens.of(context);
-  final addRail = const Color(0xFF34D399);
-  final delRail = const Color(0xFFF87171);
+  final addRail = t.ok;
+  final delRail = t.err;
+  final diffTier = resolveAmbientGlassTier(context);
+  final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
   final rowHeight = 22.0;
   return ClipRSuperellipse(
@@ -96,4 +98,6 @@ final class GlassViewport
   final wellColor = t.codeBg;
-  final noteColor = const Color(0xFF8AA0BC);
+  final noteColor = highContrast ? t.text : t.text3;
+  final borderSide = highContrast
+      ? BorderSide(color: t.sepStrong, width: 1.0)
+      : BorderSide.none;
   return DecoratedBox(child: child);
''';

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
    } catch (_) {}
  }

  Future<void> loadFamilyWithCjk(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = 0;
    for (final path in paths) {
      final f = File(path);
      if (!f.existsSync()) continue;
      try {
        final bytes = await f.readAsBytes();
        loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
        added++;
      } catch (_) {}
    }
    if (added > 0) {
      try {
        await loader.load();
      } catch (_) {}
    }
  }

  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle(
    'ArialUnicode',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  );
  await loadFamilyWithCjk('Roboto', const [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await loadFamilyWithCjk('.AppleSystemUIFont', const [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await loadFamilyWithCjk('CupertinoSystemText', const [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await loadFamilyWithCjk('CupertinoSystemDisplay', const [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('SF Mono', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('Menlo', '/System/Library/Fonts/Menlo.ttc');
  await loadSingle('Monaco', '/System/Library/Fonts/Hiragino Sans GB.ttc');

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
                  : Directory(pkgConfig.parent.uri.resolve(rootUri).toFilePath());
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
    if (dir.parent.path == dir.path) break;
    dir = dir.parent;
  }
  for (final path in candidateMaterialPaths) {
    if (File(path).existsSync()) {
      await loadSingle('MaterialIcons', path);
      break;
    }
  }
}

class _ActiveRichBackdrop extends StatelessWidget {
  const _ActiveRichBackdrop({
    required this.brightness,
    required this.child,
  });

  final Brightness brightness;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final isDark = brightness == Brightness.dark;
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: isDark
                  ? const [
                      Color(0xFF101826),
                      Color(0xFF1D223B),
                      Color(0xFF14292B),
                      Color(0xFF211826),
                    ]
                  : const [
                      Color(0xFFE7F0FF),
                      Color(0xFFF6E7F2),
                      Color(0xFFE4F7F0),
                      Color(0xFFFFF0DE),
                    ],
            ),
          ),
        ),
        Positioned(
          left: -60,
          top: -40,
          child: _ColorOrb(
            size: 240,
            color: isDark ? const Color(0x553B82F6) : const Color(0x885DA9FF),
          ),
        ),
        Positioned(
          right: -50,
          top: 100,
          child: _ColorOrb(
            size: 220,
            color: isDark ? const Color(0x55EC4899) : const Color(0x80FF78B4),
          ),
        ),
        Positioned(
          left: 30,
          bottom: 80,
          child: _ColorOrb(
            size: 240,
            color: isDark ? const Color(0x5514B8A6) : const Color(0x803ADBBF),
          ),
        ),
        Positioned(
          right: -30,
          bottom: -50,
          child: _ColorOrb(
            size: 220,
            color: isDark ? const Color(0x55F59E0B) : const Color(0x80FFB84D),
          ),
        ),
        child,
      ],
    );
  }
}

class _ColorOrb extends StatelessWidget {
  const _ColorOrb({required this.size, required this.color});
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: RadialGradient(
          colors: [color, color.withValues(alpha: 0)],
        ),
      ),
    );
  }
}

double _relativeLuminance(Color c) {
  double ch(double v) {
    return v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  }

  return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
}

double _contrastRatio(Color a, Color b) {
  final la = _relativeLuminance(a);
  final lb = _relativeLuminance(b);
  final lighter = math.max(la, lb);
  final darker = math.min(la, lb);
  return (lighter + 0.05) / (darker + 0.05);
}

Future<void> _captureBoundaryPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String outPath,
) async {
  await tester.runAsync(() async {
    await Future<void>.delayed(const Duration(milliseconds: 24));
    final boundary =
        boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) {
      throw StateError('RepaintBoundary missing for $outPath');
    }
    final image = await boundary.toImage(pixelRatio: 2.0);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    if (byteData == null) {
      throw StateError('PNG encoding failed for $outPath');
    }
    final file = File(outPath);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(byteData.buffer.asUint8List());
    image.dispose();
  });
}

void _seedDiffState(
  GrassBagController ctrl, {
  required GrassBagGlassTier tier,
}) {
  const session = ChatSessionItem(
    id: 'sess-r41-b2',
    title: 'R41-B2 内联 Diff 液态玻璃精修',
    group: '今天',
    cwd: '/Users/dev/grassbag',
  );
  ctrl.state = ctrl.state.copyWith(
    connectionPhase: ConnectionPhase.connected,
    glassTier: tier,
    sessions: [session],
    activeSessionId: session.id,
    activeWorkspace: '/Users/dev/grassbag',
    modelShort: 'Gemini Pro',
    contextPct: 52,
    contextUsedK: 104,
    contextMaxK: 200,
    workspaceCurrentPath: 'app/lib/ui/detail',
    workspaceDiffs: const [
      WorkspaceDiffRecord(
        path: 'app/lib/ui/detail/session_detail_page.dart',
        summary: '已修改',
        added: 6,
        removed: 3,
        unifiedDiff: _kSampleUnifiedDiff,
      ),
    ],
  );
}

ThemeData _themeFor(
  GrassBagAccent accent,
  Brightness brightness, {
  bool highContrast = false,
}) {
  final tokens = GrassBagTokens.resolve(
    accent,
    brightness,
    highContrast: highContrast,
  );
  final base = tokens.toMaterialTheme();
  return _fontsLoaded
      ? base.copyWith(
          textTheme: base.textTheme.apply(fontFamilyFallback: _kFallbackFamilies),
        )
      : base;
}

Widget _wrapDiffScene({
  required ProviderContainer container,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required Widget child,
  GrassBagAccent accent = GrassBagAccent.teal,
  bool reduceTransparency = false,
  bool highContrast = false,
  GlobalKey? boundaryKey,
}) {
  final framed = _ActiveRichBackdrop(
    brightness: brightness,
    child: child,
  );
  final body = boundaryKey != null
      ? RepaintBoundary(key: boundaryKey, child: framed)
      : framed;
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: _themeFor(accent, brightness, highContrast: highContrast),
      builder: (context, appChild) {
        final mq = MediaQuery.of(context);
        return MediaQuery(
          data: mq.copyWith(highContrast: highContrast),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              reduceTransparency: reduceTransparency || tier == GrassBagGlassTier.solid,
              child: DefaultTextStyle.merge(
                style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
                child: appChild ?? const SizedBox.shrink(),
              ),
            ),
          ),
        );
      },
      home: body,
    ),
  );
}

String _extractUnifiedDiffBoxSource() {
  final src = File('lib/ui/detail/session_detail_page.dart').readAsStringSync();
  final start = src.indexOf('class _UnifiedDiffCodeBox');
  expect(start, greaterThan(0), reason: '_UnifiedDiffCodeBox not found');
  final end = src.indexOf('const _goalChangedMessage', start);
  expect(end, greaterThan(start), reason: 'End marker after _UnifiedDiffCodeBox not found');
  return src.substring(start, end);
}

void main() {
  final captureDir = Platform.environment['GB_R41_B2_CAPTURE_DIR']?.trim() ?? '';
  final captureStage = Platform.environment['GB_R41_B2_CAPTURE_STAGE']?.trim() ?? '';
  final verifyPolish = captureStage != 'before';

  const nativeEventsChannel = MethodChannel('dev.grassbag/native_events');
  const nativeBridgeChannel = MethodChannel('dev.grassbag/native');

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagGlassConfig.thermalReliefLevel = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeEventsChannel, (call) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeBridgeChannel, (call) async => null);
  });

  tearDown(() {
    GrassBagGlassConfig.thermalReliefLevel = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeEventsChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeBridgeChannel, null);
  });

  if (verifyPolish) {
    group('R41-B2 static liquid glass & semantic token contracts', () {
      test('zero hardcoded cold blue-gray or diff/hunk hex colors in _UnifiedDiffCodeBox', () {
        final fullSrc = File('lib/ui/detail/session_detail_page.dart').readAsStringSync();
        expect(fullSrc.contains('0xFF0A101A'), isFalse);
        expect(fullSrc.contains('0xFF8AA0BC'), isFalse);
        expect(RegExp(r'paintTopSheen\s*:\s*true').hasMatch(fullSrc), isFalse);

        final diffSrc = _extractUnifiedDiffBoxSource();
        expect(
          RegExp(r'Color\s*\(\s*0x').hasMatch(diffSrc),
          isFalse,
          reason: '_UnifiedDiffCodeBox must derive all colors from GrassBagTokens',
        );
        expect(
          diffSrc.contains('Colors.white'),
          isFalse,
          reason: '_UnifiedDiffCodeBox must not hardcode Colors.white surface tints',
        );
        expect(diffSrc.contains('GrassBagTokens.of(context)'), isTrue);
        expect(diffSrc.contains('resolveAmbientGlassTier(context)'), isTrue);
        expect(diffSrc.contains('GlassAccessibilityData.of(context).reduceTransparency'), isTrue);
        expect(diffSrc.contains('MediaQuery.maybeHighContrastOf(context)'), isTrue);
      });
    });
  }

  group('R41-B2 _UnifiedDiffCodeBox three-tier accessibility & dual-mode matrix', () {
    final modes = <({
      String key,
      GrassBagGlassTier tier,
      bool reduceTransparency,
      bool highContrast,
    })>[
      (key: 'liquid', tier: GrassBagGlassTier.liquid, reduceTransparency: false, highContrast: false),
      (key: 'frosted', tier: GrassBagGlassTier.frosted, reduceTransparency: false, highContrast: false),
      (key: 'solid', tier: GrassBagGlassTier.solid, reduceTransparency: false, highContrast: false),
      (key: 'reduce_transparency', tier: GrassBagGlassTier.liquid, reduceTransparency: true, highContrast: false),
      (key: 'high_contrast', tier: GrassBagGlassTier.liquid, reduceTransparency: false, highContrast: true),
    ];

    for (final brightness in Brightness.values) {
      for (final mode in modes) {
        final label = '${brightness.name}/${mode.key}';
        testWidgets('renders diff viewport, hunk, truncation & rails ($label)', (tester) async {
          if (captureDir.isNotEmpty) {
            await tester.runAsync(_loadRealMacOsFontsIfPresent);
          }
          tester.view.devicePixelRatio = 2.0;
          tester.view.physicalSize = const Size(860, 1840);
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final container = ProviderContainer();
          addTearDown(container.dispose);
          _seedDiffState(container.read(appProvider.notifier), tier: mode.tier);

          final captureKey = captureDir.isNotEmpty ? GlobalKey() : null;
          await tester.pumpWidget(
            _wrapDiffScene(
              container: container,
              brightness: brightness,
              tier: mode.tier,
              reduceTransparency: mode.reduceTransparency,
              highContrast: mode.highContrast,
              boundaryKey: captureKey,
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: Center(
                  child: SizedBox(
                    width: 410,
                    height: 880,
                    child: SessionDetailContent(
                      key: ValueKey('r41-diff-$label'),
                      isTabletPane: true,
                      paneWidth: 410,
                      initialTab: 1,
                      onOpenTerminal: () {},
                      onOpenWebUi: () {},
                      onOpenHostDetail: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          );
          for (var i = 0; i < 4; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          expect(tester.takeException(), isNull);

          final t = GrassBagTokens.resolve(
            GrassBagAccent.teal,
            brightness,
            highContrast: mode.highContrast,
          );
          final isSolidOrA11y =
              mode.tier == GrassBagGlassTier.solid || mode.reduceTransparency || mode.highContrast;

          // Common structural checks
          expect(find.byKey(const ValueKey('diff-dual-gutter-column')), findsAtLeastNWidgets(1));
          expect(find.byKey(const ValueKey('diff-hunk-capsule-0')), findsOneWidget);
          expect(find.byKey(const ValueKey('diff-hunk-capsule-1')), findsOneWidget);
          expect(find.byKey(const ValueKey('diff-semantic-rail-add')), findsAtLeastNWidgets(1));
          expect(find.byKey(const ValueKey('diff-semantic-rail-del')), findsAtLeastNWidgets(1));
          expect(find.textContaining('还有 '), findsOneWidget);

          if (verifyPolish) {
            // 1) Outer viewport container, foreground border & Fresnel rim
            final viewportFinder = find.byKey(const ValueKey('diff-viewport-container'));
            expect(viewportFinder, findsOneWidget);
            final viewportDec = tester.widget<DecoratedBox>(viewportFinder).decoration as ShapeDecoration;
            final wellColor = viewportDec.color!;

            final borderFinder = find.byKey(const ValueKey('diff-viewport-border'));
            expect(borderFinder, findsOneWidget);
            final borderBox = tester.widget<DecoratedBox>(borderFinder);
            expect(borderBox.position, DecorationPosition.foreground);
            final viewportShape =
                (borderBox.decoration as ShapeDecoration).shape as RoundedSuperellipseBorder;

            final rimFinder = find.byKey(const ValueKey('diff-viewport-rim'));
            expect(rimFinder, findsOneWidget);
            final rimPainter = tester.widget<CustomPaint>(rimFinder).foregroundPainter;

            if (mode.highContrast) {
              expect(wellColor.a, closeTo(1.0, 0.001));
              expect(viewportShape.side.width, closeTo(1.0, 0.01));
              expect(viewportShape.side.color, t.sepStrong);
              expect(rimPainter, isNull);
            } else if (isSolidOrA11y) {
              expect(wellColor.a, closeTo(1.0, 0.001));
              expect(viewportShape.side.width, closeTo(0.5, 0.01));
              expect(viewportShape.side.color, t.sep);
              expect(rimPainter, isNull);
            } else {
              expect(wellColor.a, lessThan(0.96));
              expect(viewportShape.side, BorderSide.none);
              expect(rimPainter, isA<GrassBagFresnelRimPainter>());
              final p = rimPainter! as GrassBagFresnelRimPainter;
              expect(p.innerWell, isTrue);
              expect(p.paintTopSheen, isFalse);
              expect(p.frosted, mode.tier == GrassBagGlassTier.frosted);
            }

            // 2) Hunk header banner & capsule
            final hunk0Finder = find.byKey(const ValueKey('diff-hunk-banner-0'));
            final hunk1Finder = find.byKey(const ValueKey('diff-hunk-banner-1'));
            expect(hunk0Finder, findsOneWidget);
            expect(hunk1Finder, findsOneWidget);
            final hunk0Dec = tester.widget<Container>(hunk0Finder).decoration as BoxDecoration;
            final hunk1Dec = tester.widget<Container>(hunk1Finder).decoration as BoxDecoration;
            final hunk0Border = hunk0Dec.border as Border;
            final hunk1Border = hunk1Dec.border as Border;
            expect(hunk0Border.top, BorderSide.none);
            expect(hunk1Border.top.width, closeTo(mode.highContrast ? 1.0 : 0.5, 0.01));
            expect(hunk0Border.bottom.width, closeTo(mode.highContrast ? 1.0 : 0.5, 0.01));
            if (mode.highContrast) {
              expect(hunk0Dec.color!.a, closeTo(1.0, 0.001));
              expect(hunk0Border.bottom.color, t.sepStrong);
            } else if (isSolidOrA11y) {
              expect(hunk0Dec.color!.a, closeTo(1.0, 0.001));
            }

            final capsule0 = tester.widget<GrassBagFresnelGlassSurface>(
              find.byKey(const ValueKey('diff-hunk-capsule-0')),
            );
            expect(capsule0.isPill, isTrue);
            expect(capsule0.innerWell, isTrue);
            expect(capsule0.paintTopSheen, isFalse);
            if (isSolidOrA11y) {
              expect(capsule0.tintColor!.a, closeTo(1.0, 0.001));
            }

            // 3) Truncation notice bar
            final truncFinder = find.byKey(const ValueKey('diff-truncation-notice'));
            expect(truncFinder, findsOneWidget);
            final truncDec = tester.widget<Container>(truncFinder).decoration as BoxDecoration;
            final truncBorder = truncDec.border as Border;
            expect(truncBorder.top.width, closeTo(mode.highContrast ? 1.0 : 0.5, 0.01));
            if (mode.highContrast) {
              expect(truncDec.color!.a, closeTo(1.0, 0.001));
              expect(truncBorder.top.color, t.sepStrong);
            } else if (isSolidOrA11y) {
              expect(truncDec.color!.a, closeTo(1.0, 0.001));
            }
            final truncText = tester.widget<Text>(find.textContaining('还有 '));
            expect(truncText.style?.color, mode.highContrast ? t.text : t.text3);

            // 4) Semantic rails & add/del text WCAG AA contrast
            final addRail = tester.widget<Container>(
              find.byKey(const ValueKey('diff-semantic-rail-add')).first,
            );
            final delRail = tester.widget<Container>(
              find.byKey(const ValueKey('diff-semantic-rail-del')).first,
            );
            expect(addRail.color, t.ok);
            expect(delRail.color, t.err);

            final addText = tester.widget<Text>(find.text('  final addRail = t.ok;'));
            final delText = tester.widget<Text>(find.text('  final addRail = const Color(0xFF34D399);'));
            final opaqueWell = Color.alphaBlend(
              wellColor,
              t.isDark ? t.cardSolid : t.cardSolid,
            );
            expect(
              _contrastRatio(addText.style!.color!, opaqueWell),
              greaterThanOrEqualTo(4.5),
              reason: '$label: add line text must meet WCAG AA contrast',
            );
            expect(
              _contrastRatio(delText.style!.color!, opaqueWell),
              greaterThanOrEqualTo(4.5),
              reason: '$label: del line text must meet WCAG AA contrast',
            );
          }

          if (captureDir.isNotEmpty && captureKey != null) {
            final shouldCapture =
                mode.key == 'liquid' ||
                mode.key == 'reduce_transparency' ||
                mode.key == 'high_contrast';
            if (shouldCapture) {
              final prefix = captureStage.isNotEmpty ? '${captureStage}_' : '';
              await _captureBoundaryPng(
                tester,
                captureKey,
                '$captureDir/$prefix${brightness.name}_${mode.key}.png',
              );
            }
          }

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 200));
        });
      }
    }

    if (verifyPolish) {
      testWidgets('adapts diff hunk accent across all 6 GrassBagAccent themes & preserves mobile top bar', (tester) async {
        tester.view.devicePixelRatio = 2.0;
        tester.view.physicalSize = const Size(780, 1688);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        for (final accent in GrassBagAccent.values) {
          final container = ProviderContainer();
          _seedDiffState(container.read(appProvider.notifier), tier: GrassBagGlassTier.liquid);
          await tester.pumpWidget(
            _wrapDiffScene(
              container: container,
              brightness: Brightness.dark,
              tier: GrassBagGlassTier.liquid,
              accent: accent,
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: SessionDetailContent(
                  key: ValueKey('r41-mobile-${accent.name}'),
                  isTabletPane: false,
                  initialTab: 1,
                  onOpenTerminal: () {},
                  onOpenWebUi: () {},
                  onOpenHostDetail: (_) {},
                ),
              ),
            ),
          );
          for (var i = 0; i < 4; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          expect(tester.takeException(), isNull, reason: 'accent=${accent.name}');
          final t = GrassBagTokens.resolve(accent, Brightness.dark);
          final capsule = tester.widget<GrassBagFresnelGlassSurface>(
            find.byKey(const ValueKey('diff-hunk-capsule-0')),
          );
          expect(capsule.tintColor!.toARGB32() & 0x00FFFFFF, t.primaryHi.toARGB32() & 0x00FFFFFF);
          container.dispose();
        }
      });
    }
  });
}
