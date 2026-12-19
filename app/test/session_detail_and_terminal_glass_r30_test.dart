import 'dart:convert';
import 'dart:io';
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
import 'package:grassbag/ui/terminal/terminal_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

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

/// Rich multi-color active backdrop so glass translucency, Fresnel rims, and
/// edge contrast are visibly evaluated instead of sitting on a flat blank wall.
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
                      Color(0xFF0E1726),
                      Color(0xFF1B1F3A),
                      Color(0xFF122629),
                      Color(0xFF1E1624),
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
          left: -70,
          top: -50,
          child: _ColorOrb(
            size: 260,
            color: isDark ? const Color(0x553B82F6) : const Color(0x885DA9FF),
          ),
        ),
        Positioned(
          right: -60,
          top: 90,
          child: _ColorOrb(
            size: 240,
            color: isDark ? const Color(0x55EC4899) : const Color(0x80FF78B4),
          ),
        ),
        Positioned(
          left: 30,
          bottom: 120,
          child: _ColorOrb(
            size: 260,
            color: isDark ? const Color(0x5514B8A6) : const Color(0x803ADBBF),
          ),
        ),
        Positioned(
          right: -40,
          bottom: -60,
          child: _ColorOrb(
            size: 240,
            color: isDark ? const Color(0x55F59E0B) : const Color(0x80FFB84D),
          ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            child: Opacity(
              opacity: isDark ? 0.16 : 0.24,
              child: CustomPaint(
                painter: _BackdropCardGridPainter(isDark: isDark),
              ),
            ),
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

class _BackdropCardGridPainter extends CustomPainter {
  const _BackdropCardGridPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final colors = isDark
        ? const [
            Color(0xFF60A5FA),
            Color(0xFF34D399),
            Color(0xFFF472B6),
            Color(0xFFFBBF24),
          ]
        : const [
            Color(0xFF2563EB),
            Color(0xFF0D9488),
            Color(0xFFDB2777),
            Color(0xFFD97706),
          ];
    final stripePaint = Paint()..style = PaintingStyle.fill;
    for (var i = 0; i < 14; i++) {
      final y = i * (size.height / 13.0);
      stripePaint.color = colors[i % colors.length].withValues(alpha: 0.45);
      final w = (i.isEven ? 0.56 : 0.34) * size.width;
      final x = i.isEven ? 18.0 : size.width - w - 18.0;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, y, w, 18),
          const Radius.circular(9),
        ),
        stripePaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _BackdropCardGridPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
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

void _writeRealisticTerminalOutput(Terminal term) {
  term.write('\x1b[2J\x1b[H');
  term.write('\x1b[1;36mgrassbag\x1b[0m \x1b[90m~/projects/grassbag\x1b[0m '
      '\x1b[32m(style/r30-b1)\x1b[0m\r\n');
  term.write('\x1b[90m❯\x1b[0m flutter analyze --no-fatal-infos\r\n');
  term.write('Analyzing app... \x1b[32mNo issues found!\x1b[0m (1.8s)\r\n');
  term.write('\x1b[90m❯\x1b[0m flutter test test/session_detail_and_terminal_glass_r30_test.dart\r\n');
  for (var i = 0; i < 24; i++) {
    term.write(
      '\x1b[32m✓\x1b[0m [00:${(i + 1).toString().padLeft(2, '0')}] '
      '\x1b[36mglass_tier\x1b[0m case #${i + 1} '
      '\x1b[33mPASS\x1b[0m  rim=fresnel sheen=false\r\n',
    );
  }
  term.write('\x1b[91m[进程已退出 code=0]\x1b[0m\r\n');
}

void _seedDetailState(
  GrassBagController ctrl, {
  required GrassBagGlassTier tier,
}) {
  const session = ChatSessionItem(
    id: 'sess-r30-b1',
    title: 'R30-B1 详情与终端液态玻璃精修',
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
    contextPct: 74,
    contextUsedK: 148,
    contextMaxK: 200,
    workspaceCurrentPath: 'app/lib/ui/detail',
    workspaceDiffs: const [
      WorkspaceDiffRecord(
        path: 'app/assets/preview_card.png',
        summary: '二进制修改',
        added: 0,
        removed: 0,
        binary: true,
        unifiedDiff: '',
      ),
      WorkspaceDiffRecord(
        path: 'app/lib/generated/giant_bundle.dart',
        summary: '已修改',
        added: 1420,
        removed: 890,
        oversized: true,
        unifiedDiff: '',
      ),
    ],
    sessionTelemetry: const SessionTelemetry(
      stepsCount: 16,
      uncachedInputTokens: 18500,
      outputTokens: 6400,
      cacheReadTokens: 84000,
      lastModel: 'gemini-3.0-pro',
      ttftMs: 310,
      ttftSteps: 2,
      decodeMs: 52000,
      decodeTokens: 6400,
      systemTokens: 12000,
      toolsTokens: 18000,
      messageTokens: 118000,
      pressureTokens: 148000,
      contextWindow: 200000,
    ),
  );
}

ThemeData _captureAwareTheme(Brightness brightness) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final base = tokens.toMaterialTheme();
  return _fontsLoaded
      ? base.copyWith(
          textTheme: base.textTheme.apply(fontFamilyFallback: _kFallbackFamilies),
        )
      : base;
}

Widget _wrapGlassApp({
  required ProviderContainer container,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required Widget child,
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
      theme: _captureAwareTheme(brightness),
      builder: (context, appChild) {
        final mq = MediaQuery.of(context);
        return MediaQuery(
          data: mq.copyWith(highContrast: highContrast),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              reduceTransparency: tier == GrassBagGlassTier.solid,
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

void _assertNoShadows(List<BoxShadow>? shadows, String label) {
  expect(
    shadows == null || shadows.isEmpty,
    isTrue,
    reason: '$label must not keep redundant BoxShadow',
  );
}

Future<void> _sendNativeEvent(Map<String, dynamic> event) async {
  final data = const StandardMethodCodec().encodeSuccessEnvelope(event);
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage('dev.grassbag/native_events', data, (_) {});
}

void main() {
  final captureDir = Platform.environment['GB_R30_B1_CAPTURE_DIR']?.trim() ?? '';
  final captureStage = Platform.environment['GB_R30_B1_CAPTURE_STAGE']?.trim() ?? '';
  final verifyPolish = captureStage != 'before';

  const nativeEventsChannel = MethodChannel('dev.grassbag/native_events');
  const nativeBridgeChannel = MethodChannel('dev.grassbag/native');

  final launchedTabIds = <String>[];

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    launchedTabIds.clear();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagGlassConfig.thermalReliefLevel = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeEventsChannel, (call) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeBridgeChannel, (call) async {
      if (call.method == 'startLocalShell') {
        final args = call.arguments;
        if (args is Map && args['tabId'] != null) {
          launchedTabIds.add(args['tabId'].toString());
        }
        return <String, dynamic>{'ok': true, 'isPty': true};
      }
      return null;
    });
  });

  tearDown(() {
    GrassBagGlassConfig.thermalReliefLevel = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeEventsChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeBridgeChannel, null);
  });

  if (verifyPolish) {
    group('R30-B1 static liquid glass contracts', () {
      test('zero paintTopSheen: true in session_detail_page and terminal_page', () {
        final detailSrc = File('lib/ui/detail/session_detail_page.dart').readAsStringSync();
        final terminalSrc = File('lib/ui/terminal/terminal_page.dart').readAsStringSync();
        expect(RegExp(r'paintTopSheen\s*:\s*true').hasMatch(detailSrc), isFalse);
        expect(RegExp(r'paintTopSheen\s*:\s*true').hasMatch(terminalSrc), isFalse);
      });

      test('zero leftover BoxShadow in terminal_page and zero 0.6/0.7 borders in session_detail_page', () {
        final detailSrc = File('lib/ui/detail/session_detail_page.dart').readAsStringSync();
        final terminalSrc = File('lib/ui/terminal/terminal_page.dart').readAsStringSync();
        expect(
          RegExp(r'BoxShadow\s*\(').hasMatch(terminalSrc),
          isFalse,
          reason: 'All redundant manual BoxShadows in terminal_page.dart should be removed',
        );
        expect(
          RegExp(r'Border(?:\.all|Side)\([^)]*width:\s*0\.[67]\b').hasMatch(detailSrc),
          isFalse,
          reason: '0.6/0.7px hairline borders in session_detail_page.dart must stay converged to 0.5px',
        );
      });
    });
  }

  group('R30-B1 session_detail_page liquid glass polish', () {
    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in Brightness.values) {
        final label = '${tier.name}/${brightness.name}';
        testWidgets('diff notice, metric tiles & tablet terminal frame ($label)',
            (tester) async {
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
          _seedDetailState(container.read(appProvider.notifier), tier: tier);

          // 1) Diffs tab (shows binary & oversized empty patch notices)
          final diffsKey = captureDir.isNotEmpty ? GlobalKey() : null;
          await tester.pumpWidget(
            _wrapGlassApp(
              container: container,
              brightness: brightness,
              tier: tier,
              boundaryKey: diffsKey,
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: Center(
                  child: SizedBox(
                    width: 410,
                    height: 820,
                    child: SessionDetailContent(
                      key: ValueKey('r30-diffs-$label'),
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

          if (verifyPolish) {
            final noticeText = find.text('二进制文件变更，不支持行级 Diff 预览');
            expect(noticeText, findsOneWidget);
            final noticeBoxes = find.ancestor(
              of: noticeText,
              matching: find.byType(Container),
            );
            ShapeDecoration? noticeDec;
            for (final e in noticeBoxes.evaluate()) {
              final c = e.widget as Container;
              if (c.decoration is ShapeDecoration &&
                  (c.decoration as ShapeDecoration).shape is RoundedSuperellipseBorder) {
                noticeDec = c.decoration as ShapeDecoration;
                break;
              }
            }
            expect(noticeDec, isNotNull, reason: '$label: diff notice must use RoundedSuperellipseBorder');
            final noticeShape = noticeDec!.shape as RoundedSuperellipseBorder;
            final noticeRims = find
                .ancestor(of: noticeText, matching: find.byType(CustomPaint))
                .evaluate()
                .map((e) => (e.widget as CustomPaint).foregroundPainter)
                .whereType<GrassBagFresnelRimPainter>()
                .where((p) => (p.borderRadius - 12.0).abs() < 0.1)
                .toList();
            if (tier == GrassBagGlassTier.solid) {
              expect(noticeShape.side.width, closeTo(0.5, 0.01));
              expect(noticeRims, isEmpty);
            } else {
              expect(noticeShape.side, BorderSide.none);
              expect(noticeRims, isNotEmpty);
              expect(noticeRims.first.paintTopSheen, isFalse);
            }
          }

          if (captureDir.isNotEmpty && diffsKey != null) {
            final prefix = captureStage.isNotEmpty ? '${captureStage}_' : '';
            await _captureBoundaryPng(
              tester,
              diffsKey,
              '$captureDir/${prefix}detail_diffs_${tier.name}_${brightness.name}.png',
            );
          }

          // 2) Telemetry tab (shows accentColor != null _MetricTile cells)
          final telKey = captureDir.isNotEmpty ? GlobalKey() : null;
          await tester.pumpWidget(
            _wrapGlassApp(
              container: container,
              brightness: brightness,
              tier: tier,
              boundaryKey: telKey,
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: Center(
                  child: SizedBox(
                    width: 410,
                    height: 820,
                    child: SessionDetailContent(
                      key: ValueKey('r30-telemetry-$label'),
                      isTabletPane: true,
                      paneWidth: 410,
                      initialTab: 4,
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

          if (verifyPolish) {
            // Context >= 65% and cache hit rate >= 60% both trigger accentColor != null.
            final hitLabel = find.text('缓存命中');
            expect(hitLabel, findsOneWidget);
            final tileBoxes = find.ancestor(
              of: hitLabel,
              matching: find.byType(Container),
            );
            ShapeDecoration? tileDec;
            for (final e in tileBoxes.evaluate()) {
              final c = e.widget as Container;
              if (c.decoration is ShapeDecoration &&
                  (c.decoration as ShapeDecoration).shape is RoundedSuperellipseBorder) {
                tileDec = c.decoration as ShapeDecoration;
                break;
              }
            }
            expect(tileDec, isNotNull, reason: '$label: accent _MetricTile decoration missing');
            final tileShape = tileDec!.shape as RoundedSuperellipseBorder;
            final tileRims = find
                .ancestor(of: hitLabel, matching: find.byType(CustomPaint))
                .evaluate()
                .map((e) => (e.widget as CustomPaint).foregroundPainter)
                .whereType<GrassBagFresnelRimPainter>()
                .where((p) => (p.borderRadius - 12.0).abs() < 0.1)
                .toList();
            if (tier == GrassBagGlassTier.solid) {
              expect(tileShape.side.width, closeTo(0.5, 0.01));
              expect(tileRims, isEmpty);
            } else {
              expect(tileShape.side, BorderSide.none);
              expect(tileRims, isNotEmpty);
              expect(tileRims.first.paintTopSheen, isFalse);
              expect(tileRims.first.tinted, isTrue);
            }
          }

          if (captureDir.isNotEmpty && telKey != null) {
            final prefix = captureStage.isNotEmpty ? '${captureStage}_' : '';
            await _captureBoundaryPng(
              tester,
              telKey,
              '$captureDir/${prefix}detail_telemetry_${tier.name}_${brightness.name}.png',
            );
          }

          // 3) Tablet Terminal tab (shows embedded terminal superellipse frame)
          final tabTermKey = captureDir.isNotEmpty ? GlobalKey() : null;
          await tester.pumpWidget(
            _wrapGlassApp(
              container: container,
              brightness: brightness,
              tier: tier,
              boundaryKey: tabTermKey,
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: Center(
                  child: SizedBox(
                    width: 410,
                    height: 820,
                    child: SessionDetailContent(
                      key: ValueKey('r30-tab-term-$label'),
                      isTabletPane: true,
                      paneWidth: 410,
                      initialTab: 2,
                      onOpenTerminal: () {},
                      onOpenWebUi: () {},
                      onOpenHostDetail: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          );
          for (var i = 0; i < 6; i++) {
            await tester.pump(const Duration(milliseconds: 60));
          }
          expect(tester.takeException(), isNull);

          if (verifyPolish) {
            final frameFinder = find.byKey(const ValueKey('tablet-embedded-terminal-frame'));
            expect(frameFinder, findsOneWidget);
            final frameBox = tester.widget<DecoratedBox>(frameFinder);
            expect(frameBox.position, DecorationPosition.foreground);
            final frameDec = frameBox.decoration as ShapeDecoration;
            final frameShape = frameDec.shape as RoundedSuperellipseBorder;
            final frameRims = find
                .descendant(of: frameFinder, matching: find.byType(CustomPaint))
                .evaluate()
                .map((e) => (e.widget as CustomPaint).foregroundPainter)
                .whereType<GrassBagFresnelRimPainter>()
                .where((p) => (p.borderRadius - 18.0).abs() < 0.1)
                .toList();
            if (tier == GrassBagGlassTier.solid) {
              expect(frameShape.side.width, closeTo(0.5, 0.01));
              expect(frameRims, isEmpty);
            } else {
              expect(frameShape.side, BorderSide.none);
              expect(frameRims, isNotEmpty);
              expect(frameRims.first.paintTopSheen, isFalse);
            }
          }

          if (captureDir.isNotEmpty && tabTermKey != null) {
            final prefix = captureStage.isNotEmpty ? '${captureStage}_' : '';
            await _captureBoundaryPng(
              tester,
              tabTermKey,
              '$captureDir/${prefix}detail_terminal_frame_${tier.name}_${brightness.name}.png',
            );
          }

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 1));
        });
      }
    }
  });

  group('R30-B1 terminal_page liquid glass polish', () {
    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in Brightness.values) {
        final label = '${tier.name}/${brightness.name}';
        testWidgets(
          'console card, exited pills, lock pill & keycaps ($label)',
          variant: const TargetPlatformVariant({TargetPlatform.android}),
          (tester) async {
          if (captureDir.isNotEmpty) {
            await tester.runAsync(_loadRealMacOsFontsIfPresent);
          }
          tester.view.devicePixelRatio = 2.0;
          tester.view.physicalSize = const Size(780, 1688);
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final container = ProviderContainer();
          addTearDown(container.dispose);
          final ctrl = container.read(appProvider.notifier);
          ctrl.state = ctrl.state.copyWith(
            glassTier: tier,
            activeWorkspace: '/Users/dev/r30-b1-${tier.name}-${brightness.name}',
          );

          final boundaryKey = captureDir.isNotEmpty ? GlobalKey() : null;
          await tester.pumpWidget(
            _wrapGlassApp(
              container: container,
              brightness: brightness,
              tier: tier,
              boundaryKey: boundaryKey,
              child: const TerminalPage(),
            ),
          );

          for (var i = 0; i < 6; i++) {
            await tester.pump(const Duration(milliseconds: 60));
          }

          final termViewFinder = find.byType(TerminalView);
          expect(termViewFinder, findsOneWidget);
          final termView = tester.widget<TerminalView>(termViewFinder);
          _writeRealisticTerminalOutput(termView.terminal);
          await tester.pump(const Duration(milliseconds: 80));

          // Simulate local shell exit so the real 「重启终端」 & 「发给助手分析」 pills appear.
          for (final id in launchedTabIds) {
            await _sendNativeEvent({
              'type': 'local_term_exit',
              'data': {'tabId': id, 'exitCode': 0},
            });
          }
          await tester.pump(const Duration(milliseconds: 120));
          expect(
            find.text('重启终端'),
            findsOneWidget,
            reason: '$label: exited terminal should show 重启终端 button (launchedTabIds=$launchedTabIds)',
          );

          // Expand 2 rows & double-tap Ctrl for lock pill.
          final toggleTwoRow = find.byKey(const ValueKey('term-toggle-two-row-keys'));
          if (toggleTwoRow.evaluate().isNotEmpty) {
            await tester.tap(toggleTwoRow.first);
            await tester.pump(const Duration(milliseconds: 120));
          }
          final ctrlKey = find.byKey(const ValueKey('term-extra-key-ctrl'));
          if (ctrlKey.evaluate().isNotEmpty) {
            await tester.tap(ctrlKey);
            await tester.pump(const Duration(milliseconds: 80));
            await tester.tap(ctrlKey);
            await tester.pump(const Duration(milliseconds: 120));
          }

          // Scroll up slightly to reveal 「回到底部」 pill.
          final scrollableFinder = find.descendant(
            of: termViewFinder,
            matching: find.byType(Scrollable),
          );
          if (scrollableFinder.evaluate().isNotEmpty) {
            final scrollState = tester.state<ScrollableState>(scrollableFinder.first);
            if (scrollState.position.hasContentDimensions &&
                scrollState.position.maxScrollExtent > 120) {
              scrollState.position.jumpTo(0);
              await tester.pump(const Duration(milliseconds: 180));
            }
          }

          expect(tester.takeException(), isNull);

          if (verifyPolish) {
            // 1. Console card: no hard light-mode border in glass tiers, no shadows in any tier
            final clipFinder = find.byType(ClipRSuperellipse);
            final cardBoxes = find.ancestor(
              of: clipFinder.first,
              matching: find.byType(DecoratedBox),
            );
            ShapeDecoration? consoleDec;
            for (final e in cardBoxes.evaluate()) {
              final d = (e.widget as DecoratedBox).decoration;
              if (d is ShapeDecoration && d.shape is RoundedSuperellipseBorder) {
                consoleDec = d;
                break;
              }
            }
            expect(consoleDec, isNotNull);
            final consoleShape = consoleDec!.shape as RoundedSuperellipseBorder;
            _assertNoShadows(consoleDec.shadows, '$label consoleCard');
            if (tier == GrassBagGlassTier.solid) {
              expect(consoleShape.side.width, closeTo(0.55, 0.01));
            } else {
              expect(
                consoleShape.side,
                BorderSide.none,
                reason: '$label consoleCard must remove hard border in liquid/frosted (even light mode)',
              );
            }

            // 2. Restart & Quote buttons: no LinearGradient, no shadows, paintTopSheen: false
            for (final btnLabel in ['重启终端', '发给助手分析']) {
              final finder = find.text(btnLabel);
              expect(finder, findsOneWidget, reason: '$label missing $btnLabel button');
              ShapeDecoration? dec;
              for (final e in find.ancestor(of: finder, matching: find.byType(Container)).evaluate()) {
                final c = e.widget as Container;
                if (c.decoration is ShapeDecoration &&
                    (c.decoration as ShapeDecoration).shape is StadiumBorder) {
                  dec = c.decoration as ShapeDecoration;
                  break;
                }
              }
              expect(dec, isNotNull, reason: '$label $btnLabel ShapeDecoration missing');
              expect(dec!.gradient, isNull, reason: '$label $btnLabel must drop manual LinearGradient');
              _assertNoShadows(dec.shadows, '$label $btnLabel');
              final rims = find
                  .ancestor(of: finder, matching: find.byType(CustomPaint))
                  .evaluate()
                  .map((e) => (e.widget as CustomPaint).foregroundPainter)
                  .whereType<GrassBagFresnelRimPainter>()
                  .toList();
              if (tier == GrassBagGlassTier.solid) {
                expect((dec.shape as StadiumBorder).side.width, closeTo(0.55, 0.01));
                expect(rims, isEmpty);
              } else {
                expect((dec.shape as StadiumBorder).side, BorderSide.none);
                expect(rims, isNotEmpty);
                expect(rims.first.paintTopSheen, isFalse);
              }
            }

            // 3. Keycap, lock pill & scroll-bottom pill: zero shadows
            if (find.text('CTRL 锁定').evaluate().isNotEmpty) {
              for (final e in find
                  .ancestor(of: find.text('CTRL 锁定'), matching: find.byType(Container))
                  .evaluate()) {
                final c = e.widget as Container;
                if (c.decoration is ShapeDecoration &&
                    (c.decoration as ShapeDecoration).shape is StadiumBorder) {
                  _assertNoShadows((c.decoration as ShapeDecoration).shadows, '$label lock pill');
                  break;
                }
              }
            }
            if (find.text('回到底部').evaluate().isNotEmpty) {
              for (final e in find
                  .ancestor(of: find.text('回到底部'), matching: find.byType(Container))
                  .evaluate()) {
                final c = e.widget as Container;
                if (c.decoration is ShapeDecoration &&
                    (c.decoration as ShapeDecoration).shape is StadiumBorder) {
                  _assertNoShadows((c.decoration as ShapeDecoration).shadows, '$label scroll-bottom');
                  break;
                }
              }
            }
            if (ctrlKey.evaluate().isNotEmpty) {
              for (final e in find
                  .descendant(of: ctrlKey, matching: find.byType(Container))
                  .evaluate()) {
                final c = e.widget as Container;
                if (c.decoration is ShapeDecoration &&
                    (c.decoration as ShapeDecoration).shape is RoundedSuperellipseBorder) {
                  _assertNoShadows((c.decoration as ShapeDecoration).shadows, '$label keycap');
                  break;
                }
              }
            }
          }

          if (captureDir.isNotEmpty && boundaryKey != null) {
            final prefix = captureStage.isNotEmpty ? '${captureStage}_' : '';
            await _captureBoundaryPng(
              tester,
              boundaryKey,
              '$captureDir/${prefix}terminal_${tier.name}_${brightness.name}.png',
            );
          }

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 1));
        });
      }
    }
  });
}
