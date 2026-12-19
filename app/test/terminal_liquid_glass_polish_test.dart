import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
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

Future<void> _captureBoundaryPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String outputPath,
) async {
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2.0);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final bytes = byteData!.buffer.asUint8List();
    final outFile = File(outputPath);
    outFile.parent.createSync(recursive: true);
    await outFile.writeAsBytes(bytes, flush: true);
  });
}

void _writeRealisticTerminalOutput(Terminal term) {
  term.write('\x1b[2J\x1b[H');
  final lines = <String>[
    '\x1b[1;36m~/orca/grassbag\x1b[0m \x1b[32m(style/r16-b1)\x1b[0m \$ git status -s',
    ' M app/lib/ui/terminal/terminal_page.dart',
    '?? app/test/terminal_liquid_glass_polish_test.dart',
    '',
    '\x1b[1;36m~/orca/grassbag/app\x1b[0m \$ flutter analyze lib/ui/terminal/terminal_page.dart',
    'Analyzing terminal_page.dart...                    \x1b[32m0.8s\x1b[0m',
    '\x1b[1;32mNo issues found!\x1b[0m (ran in 0.8s)',
    '',
    '\x1b[1;36m~/orca/grassbag/app\x1b[0m \$ flutter test test/terminal_liquid_glass_polish_test.dart',
    '00:01 \x1b[32m+4\x1b[0m: Liquid glass tab pills use clear fill & Fresnel rim',
    '00:02 \x1b[32m+8\x1b[0m: Console frame hairline border across all 3 tiers',
    '00:03 \x1b[32m+12\x1b[0m: Keycaps & floating pills disable plastic top sheen',
    '\x1b[1;32m00:03 +12: All tests passed!\x1b[0m',
    '',
    '\x1b[90m# 终端渲染回归 · 穿底折射与高对比度文本采样\x1b[0m',
    '\x1b[33mWARN\x1b[0m  solid fallback: neutral hairline border (no #2B3746)',
    '\x1b[34mINFO\x1b[0m  shadows: contact shadow alpha <= 0.08, blur <= 10pt',
    '\x1b[35mSPEC\x1b[0m  keycaps: paintTopSheen = false, zero colored outer glow',
    '\x1b[32mOK  \x1b[0m  header: GrassBagGlassPage + CircleButton preserved',
    '',
    for (var i = 1; i <= 26; i++)
      '\x1b[90m[12:14:${i.toString().padLeft(2, '0')}]\x1b[0m \x1b[36mpty-0\x1b[0m streaming chunk #$i  status=\x1b[32m200 OK\x1b[0m  latency=${11 + (i % 7)}ms',
    '\x1b[1;36m~/orca/grassbag/app\x1b[0m \$ ls -lh lib/ui/terminal/',
    '-rw-r--r--  1 dev  staff  178K Dec 19 12:14 terminal_page.dart',
    '\x1b[1;36m~/orca/grassbag/app\x1b[0m \$ _',
  ];
  for (final line in lines) {
    term.write('$line\r\n');
  }
}

Future<void> _pumpTerminalHarness(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  GlobalKey? boundaryKey,
  bool expandTwoRows = true,
  bool addSecondTab = false,
  bool lockCtrl = false,
  bool scrollUpForBottomButton = false,
}) async {
  const logicalSize = Size(390, 844);
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize =
      Size(logicalSize.width * 2.0, logicalSize.height * 2.0);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final container = ProviderContainer();
  addTearDown(container.dispose);
  final ctrl = container.read(appProvider.notifier);
  ctrl.state = ctrl.state.copyWith(
    glassTier: tier,
    activeWorkspace: '/Users/dev/projects/grassbag',
  );

  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final captureTheme = _fontsLoaded
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamilyFallback: _kFallbackFamilies,
          ),
        )
      : baseTheme;
  final content = boundaryKey != null
      ? RepaintBoundary(key: boundaryKey, child: const TerminalPage())
      : const TerminalPage();

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: captureTheme,
        builder: (context, child) {
          return GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              reduceTransparency: tier == GrassBagGlassTier.solid,
              child: DefaultTextStyle.merge(
                style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
                child: child ?? const SizedBox.shrink(),
              ),
            ),
          );
        },
        home: content,
      ),
    ),
  );

  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }

  // Inject realistic ANSI output so real terminal text sits directly under
  // floating modifier-latch & scroll-to-bottom glass pills.
  final termViewFinder = find.byType(TerminalView);
  expect(termViewFinder, findsOneWidget);
  final termView = tester.widget<TerminalView>(termViewFinder);
  _writeRealisticTerminalOutput(termView.terminal);
  await tester.pump(const Duration(milliseconds: 120));

  if (addSecondTab) {
    final addIcon = find.byIcon(CupertinoIcons.add);
    if (addIcon.evaluate().isNotEmpty) {
      await tester.tap(addIcon.first);
      await tester.pump(const Duration(milliseconds: 220));
      final activeViews = find.byType(TerminalView);
      if (activeViews.evaluate().isNotEmpty) {
        _writeRealisticTerminalOutput(
          tester.widget<TerminalView>(activeViews.last).terminal,
        );
      }
      await tester.pump(const Duration(milliseconds: 120));
    }
  }

  if (expandTwoRows) {
    final toggleTwoRow = find.byKey(const ValueKey('term-toggle-two-row-keys'));
    if (toggleTwoRow.evaluate().isNotEmpty) {
      await tester.tap(toggleTwoRow);
      await tester.pump(const Duration(milliseconds: 220));
    }
  }

  if (lockCtrl) {
    final ctrlKey = find.byKey(const ValueKey('term-extra-key-ctrl'));
    expect(ctrlKey, findsOneWidget);
    await tester.longPress(ctrlKey);
    // Let the transient lock toast fade out so the extra-keys dock is unobstructed in screenshots.
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 4));
  }

  if (scrollUpForBottomButton) {
    final activeViews = find.byType(TerminalView);
    final activeView = tester.widget<TerminalView>(
      activeViews.evaluate().length > 1 ? activeViews.last : activeViews.first,
    );
    final scrollController = activeView.scrollController;
    if (scrollController != null &&
        scrollController.hasClients &&
        scrollController.position.maxScrollExtent > 120) {
      scrollController.jumpTo(0);
      await tester.pump(const Duration(milliseconds: 260));
    }
  }
}

void _assertNoHeavyShadows(
  List<BoxShadow>? shadows, {
  required String label,
  double maxAlpha = 0.08 + 1e-6,
  double maxBlur = 12.0,
}) {
  if (shadows == null || shadows.isEmpty) return;
  for (final s in shadows) {
    expect(
      s.color.a,
      lessThanOrEqualTo(maxAlpha),
      reason: '$label shadow alpha ${s.color.a} exceeds $maxAlpha (${s.color})',
    );
    expect(
      s.blurRadius,
      lessThanOrEqualTo(maxBlur),
      reason: '$label shadow blur ${s.blurRadius} exceeds $maxBlur',
    );
  }
}

void _assertTabPillPolish(
  WidgetTester tester, {
  required GrassBagGlassTier tier,
  required String label,
}) {
  // Locate both inactive ('bash') and active ('bash #2') tab pills.
  final tabText = find.text('bash #2');
  final tabFinder = tabText.evaluate().isNotEmpty ? tabText : find.text('bash');
  expect(tabFinder, findsAtLeastNWidgets(1), reason: '$label: tab title missing');

  for (final candidate in <Finder>[find.text('bash'), find.text('bash #2')]) {
    if (candidate.evaluate().isEmpty) continue;
    final pillContainerFinder = find.ancestor(
      of: candidate.first,
      matching: find.byType(AnimatedContainer),
    );
    expect(
      pillContainerFinder,
      findsAtLeastNWidgets(1),
      reason: '$label: tab AnimatedContainer missing',
    );
    final container =
        tester.widget<AnimatedContainer>(pillContainerFinder.first);
    final dec = container.decoration;
    expect(dec, isA<BoxDecoration>(), reason: '$label: expected BoxDecoration');
    final boxDec = dec! as BoxDecoration;

    expect(
      boxDec.gradient,
      isNull,
      reason: '$label: tab pill must not use 45° LinearGradient',
    );
    _assertNoHeavyShadows(boxDec.boxShadow, label: '$label tab pill');
    expect(
      boxDec.boxShadow ?? const <BoxShadow>[],
      isEmpty,
      reason: '$label: tab pill must remove colored BoxShadow',
    );

    final customPaints = find.ancestor(
      of: pillContainerFinder.first,
      matching: find.byType(CustomPaint),
    );
    final rimPainters = customPaints
        .evaluate()
        .map((e) => (e.widget as CustomPaint).foregroundPainter)
        .whereType<GrassBagFresnelRimPainter>()
        .toList();

    if (tier == GrassBagGlassTier.solid) {
      expect(
        rimPainters,
        isEmpty,
        reason: '$label: solid tier tab pill should omit Fresnel rim painter',
      );
      expect(
        boxDec.color,
        isNotNull,
        reason: '$label: solid tab needs flat color',
      );
    } else {
      expect(
        rimPainters,
        isNotEmpty,
        reason: '$label: non-solid tab pill should render GrassBagFresnelRimPainter',
      );
      expect(
        rimPainters.first.paintTopSheen,
        isFalse,
        reason: '$label: tab pill Fresnel rim must disable top sheen',
      );
      expect(
        rimPainters.first.strokeWidth ?? 1.0,
        lessThanOrEqualTo(0.70),
        reason: '$label: tab pill Fresnel rim stroke should stay restrained',
      );
      expect(
        boxDec.color,
        isNotNull,
        reason: '$label: translucent tab pill should use clear color fill',
      );
    }
  }
}

void _assertConsoleCardPolish(
  WidgetTester tester, {
  required GrassBagGlassTier tier,
  required String label,
}) {
  final clipFinder = find.byType(ClipRSuperellipse);
  expect(clipFinder, findsAtLeastNWidgets(1), reason: '$label: console ClipRSuperellipse missing');

  final cardBoxFinder = find.ancestor(
    of: clipFinder.first,
    matching: find.byType(DecoratedBox),
  );
  expect(cardBoxFinder, findsAtLeastNWidgets(1), reason: '$label: console DecoratedBox missing');

  ShapeDecoration? matched;
  DecoratedBox? matchedBox;
  for (final e in cardBoxFinder.evaluate()) {
    final box = e.widget as DecoratedBox;
    final d = box.decoration;
    if (d is ShapeDecoration && d.shape is RoundedSuperellipseBorder) {
      matched = d;
      matchedBox = box;
      break;
    }
  }
  expect(matched, isNotNull, reason: '$label: console ShapeDecoration missing');
  final shape = matched!.shape as RoundedSuperellipseBorder;

  // Strictly forbid old hard gray-blue solid fallback stroke.
  expect(
    shape.side.color,
    isNot(const Color(0xFF2B3746)),
    reason: '$label: hard gray-blue #2B3746 border must be removed',
  );
  if (shape.side != BorderSide.none) {
    expect(
      shape.side.width,
      lessThanOrEqualTo(0.65),
      reason: '$label: console border width ${shape.side.width} exceeds hairline',
    );
  }
  _assertNoHeavyShadows(
    matched.shadows,
    label: '$label consoleCard',
    maxAlpha: 0.08 + 1e-6,
    maxBlur: 12.0,
  );

  if (matchedBox != null) {
    final cardPaintFinder = find.ancestor(
      of: find.byWidget(matchedBox),
      matching: find.byType(CustomPaint),
    );
    final rims = cardPaintFinder
        .evaluate()
        .map((e) => (e.widget as CustomPaint).foregroundPainter)
        .whereType<GrassBagFresnelRimPainter>()
        .where((p) => (p.borderRadius - 24.0).abs() < 0.1)
        .toList();
    if (tier == GrassBagGlassTier.solid) {
      expect(rims, isEmpty, reason: '$label: solid console omits rim painter');
    } else {
      expect(rims, isNotEmpty, reason: '$label: glass console needs rim painter');
      expect(rims.first.paintTopSheen, isFalse);
      expect(rims.first.strokeWidth ?? 1.0, lessThanOrEqualTo(0.65));
    }
  }
}

void _assertKeycapPolish(
  WidgetTester tester, {
  required GrassBagGlassTier tier,
  required String label,
  required ValueKey<String> keycapKey,
}) {
  final keyFinder = find.byKey(keycapKey);
  expect(keyFinder, findsOneWidget, reason: '$label: keycap $keycapKey missing');

  final containerFinder = find.descendant(
    of: keyFinder,
    matching: find.byType(Container),
  );
  ShapeDecoration? dec;
  for (final e in containerFinder.evaluate()) {
    final c = e.widget as Container;
    if (c.decoration is ShapeDecoration &&
        (c.decoration as ShapeDecoration).shape is RoundedSuperellipseBorder) {
      dec = c.decoration as ShapeDecoration;
      break;
    }
  }
  expect(dec, isNotNull, reason: '$label: keycap ShapeDecoration missing');
  expect(
    dec!.gradient,
    isNull,
    reason: '$label: keycap should use clean translucent fill without vertical plastic gradient',
  );
  _assertNoHeavyShadows(
    dec.shadows,
    label: '$label keycap',
    maxAlpha: 0.08 + 1e-6,
    maxBlur: 6.0,
  );

  final rims = find
      .descendant(of: keyFinder, matching: find.byType(CustomPaint))
      .evaluate()
      .map((e) => (e.widget as CustomPaint).foregroundPainter)
      .whereType<GrassBagFresnelRimPainter>()
      .toList();

  if (tier == GrassBagGlassTier.solid) {
    expect(rims, isEmpty, reason: '$label: solid keycap omits rim painter');
  } else {
    expect(rims, isNotEmpty, reason: '$label: glass keycap needs rim painter');
    expect(
      rims.first.paintTopSheen,
      isFalse,
      reason: '$label: keycap must set paintTopSheen: false',
    );
  }
}

void _assertModifierLockPillPolish(
  WidgetTester tester, {
  required GrassBagGlassTier tier,
  required String label,
}) {
  final pillText = find.text('CTRL 锁定');
  expect(pillText, findsOneWidget, reason: '$label: CTRL 锁定 pill missing');

  final pillContainerFinder = find.ancestor(
    of: pillText,
    matching: find.byType(Container),
  );
  ShapeDecoration? dec;
  for (final e in pillContainerFinder.evaluate()) {
    final c = e.widget as Container;
    if (c.decoration is ShapeDecoration &&
        (c.decoration as ShapeDecoration).shape is StadiumBorder) {
      dec = c.decoration as ShapeDecoration;
      break;
    }
  }
  expect(dec, isNotNull, reason: '$label: lock pill ShapeDecoration missing');
  expect(dec!.gradient, isNull, reason: '$label: lock pill removes gradient');
  _assertNoHeavyShadows(
    dec.shadows,
    label: '$label lock pill',
    maxAlpha: 0.08 + 1e-6,
    maxBlur: 8.0,
  );

  final rims = find
      .ancestor(of: pillText, matching: find.byType(CustomPaint))
      .evaluate()
      .map((e) => (e.widget as CustomPaint).foregroundPainter)
      .whereType<GrassBagFresnelRimPainter>()
      .toList();

  if (tier == GrassBagGlassTier.solid) {
    expect(rims, isEmpty, reason: '$label: solid lock pill omits rim painter');
  } else {
    expect(rims, isNotEmpty, reason: '$label: glass lock pill needs rim painter');
    expect(rims.first.paintTopSheen, isFalse);
  }
}

void _assertScrollBottomButtonPolish(
  WidgetTester tester, {
  required GrassBagGlassTier tier,
  required String label,
}) {
  final btnText = find.text('回到底部');
  expect(btnText, findsOneWidget, reason: '$label: 回到底部 button missing');

  final btnContainerFinder = find.ancestor(
    of: btnText,
    matching: find.byType(Container),
  );
  ShapeDecoration? dec;
  for (final e in btnContainerFinder.evaluate()) {
    final c = e.widget as Container;
    if (c.decoration is ShapeDecoration &&
        (c.decoration as ShapeDecoration).shape is StadiumBorder) {
      dec = c.decoration as ShapeDecoration;
      break;
    }
  }
  expect(dec, isNotNull, reason: '$label: scroll-bottom ShapeDecoration missing');
  _assertNoHeavyShadows(
    dec!.shadows,
    label: '$label scroll-bottom pill',
    maxAlpha: 0.08 + 1e-6,
    maxBlur: 8.0,
  );

  final rims = find
      .ancestor(of: btnText, matching: find.byType(CustomPaint))
      .evaluate()
      .map((e) => (e.widget as CustomPaint).foregroundPainter)
      .whereType<GrassBagFresnelRimPainter>()
      .toList();

  if (tier == GrassBagGlassTier.solid) {
    expect(rims, isEmpty, reason: '$label: solid scroll-bottom omits rim painter');
  } else {
    expect(rims, isNotEmpty, reason: '$label: glass scroll-bottom needs rim painter');
    expect(rims.first.paintTopSheen, isFalse);
  }
}

void main() {
  final captureDir = Platform.environment['GB_R16_B1_CAPTURE_DIR']?.trim() ?? '';
  final captureStage =
      Platform.environment['GB_R16_B1_CAPTURE_STAGE']?.trim() ?? '';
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
        .setMockMethodCallHandler(nativeBridgeChannel, (call) async {
      if (call.method == 'startLocalShell') {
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

  testWidgets('preserves floating liquid glass header structure across tiers',
      (tester) async {
    await _pumpTerminalHarness(
      tester,
      brightness: Brightness.dark,
      tier: GrassBagGlassTier.liquid,
    );
    expect(tester.takeException(), isNull);
    expect(find.byType(GrassBagGlassPage), findsOneWidget);
    expect(find.byType(GrassBagGlassCircleButton), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  for (final tier in GrassBagGlassTier.values) {
    for (final brightness in Brightness.values) {
      final label = '${tier.name}/${brightness.name}';
      testWidgets('R16-B1 terminal liquid glass polish ($label)', (tester) async {
        if (captureDir.isNotEmpty) {
          await tester.runAsync(_loadRealMacOsFontsIfPresent);
        }
        final boundaryKey = captureDir.isNotEmpty ? GlobalKey() : null;
        await _pumpTerminalHarness(
          tester,
          brightness: brightness,
          tier: tier,
          boundaryKey: boundaryKey,
          expandTwoRows: true,
          addSecondTab: true,
          lockCtrl: true,
          scrollUpForBottomButton: true,
        );
        expect(tester.takeException(), isNull);

        if (verifyPolish) {
          _assertTabPillPolish(tester, tier: tier, label: label);
          _assertConsoleCardPolish(tester, tier: tier, label: label);
          _assertKeycapPolish(
            tester,
            tier: tier,
            label: '$label (ctrl-locked)',
            keycapKey: const ValueKey('term-extra-key-ctrl'),
          );
          _assertKeycapPolish(
            tester,
            tier: tier,
            label: '$label (alt-default)',
            keycapKey: const ValueKey('term-extra-key-alt'),
          );
          _assertModifierLockPillPolish(tester, tier: tier, label: label);
          if (find.text('回到底部').evaluate().isNotEmpty) {
            _assertScrollBottomButtonPolish(tester, tier: tier, label: label);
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
        await tester.pump(const Duration(seconds: 2));
      });
    }
  }
}
