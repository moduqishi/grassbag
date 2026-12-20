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
    '\x1b[1;36m~/orca/grassbag\x1b[0m \x1b[32m(r41-b1)\x1b[0m \$ git status -s',
    ' M app/lib/ui/terminal/terminal_page.dart',
    '?? app/test/terminal_page_glass_a11y_r41_test.dart',
    '',
    '\x1b[1;36m~/orca/grassbag/app\x1b[0m \$ flutter analyze lib/ui/terminal/',
    'Analyzing terminal_page.dart...                    \x1b[32m0.7s\x1b[0m',
    '\x1b[1;32mNo issues found!\x1b[0m (ran in 0.7s)',
    '',
    '\x1b[1;36m~/orca/grassbag/app\x1b[0m \$ flutter test test/terminal_page_glass_a11y_r41_test.dart',
    '00:01 \x1b[32m+3\x1b[0m: Tab capsule 3-tier a11y material & rim guard',
    '00:02 \x1b[32m+6\x1b[0m: Extra keys tray opaque solid & 1.0px HC border',
    '00:03 \x1b[32m+9\x1b[0m: _TerminalGlassKeycap normal/RT/HC parity',
    '\x1b[1;32m00:03 +9: All tests passed!\x1b[0m',
    '',
    '\x1b[90m# R41-B1 三档无障碍材质巡检\x1b[0m',
    '\x1b[32mOK  \x1b[0m  normal: clear liquid glass + Fresnel rim',
    '\x1b[33mA11Y\x1b[0m  reduceTransparency: opaque neutral solid fill',
    '\x1b[35mCONT\x1b[0m  highContrast: 1.0px semantic border, no rim',
    '\x1b[34mINFO\x1b[0m  header: floating liquid glass bar preserved',
    '',
    for (var i = 1; i <= 18; i++)
      '\x1b[90m[21:14:${i.toString().padLeft(2, '0')}]\x1b[0m \x1b[36mpty-0\x1b[0m frame #$i  tier=3  a11y=\x1b[32mPASS\x1b[0m',
    '\x1b[1;36m~/orca/grassbag/app\x1b[0m \$ _',
  ];
  for (final line in lines) {
    term.write('$line\r\n');
  }
}

enum _A11yMode {
  normal('normal'),
  reduceTransparency('reduce_transparency'),
  highContrast('high_contrast');

  const _A11yMode(this.slug);
  final String slug;
}

Future<void> _pumpTerminalHarness(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier requestedTier,
  required _A11yMode a11yMode,
  bool disableAnimations = false,
  bool resolveHighContrastTokens = true,
  bool wrapGlassTierScope = true,
  GlobalKey? boundaryKey,
  bool expandTwoRows = true,
  bool addSecondTab = true,
  bool lockCtrl = true,
}) async {
  const logicalSize = Size(390, 844);
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize =
      Size(logicalSize.width * 2.0, logicalSize.height * 2.0);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final reduceTransparency = a11yMode == _A11yMode.reduceTransparency;
  final highContrast = a11yMode == _A11yMode.highContrast;

  final container = ProviderContainer();
  addTearDown(container.dispose);
  final ctrl = container.read(appProvider.notifier);
  ctrl.state = ctrl.state.copyWith(
    glassTier: requestedTier,
    activeWorkspace: '/Users/dev/projects/grassbag',
  );

  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: resolveHighContrastTokens && highContrast,
  );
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
          final mq = MediaQuery.of(context);
          Widget inner = GlassAccessibilityScope(
            reduceTransparency: reduceTransparency,
            reduceMotion: disableAnimations,
            child: DefaultTextStyle.merge(
              style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
              child: child ?? const SizedBox.shrink(),
            ),
          );
          if (wrapGlassTierScope) {
            inner = GrassBagGlassTierScope(
              tier: requestedTier,
              child: inner,
            );
          }
          return MediaQuery(
            data: mq.copyWith(
              highContrast: highContrast,
              disableAnimations: disableAnimations,
              padding: const EdgeInsets.only(top: 44, bottom: 20),
              viewPadding: const EdgeInsets.only(top: 44, bottom: 20),
            ),
            child: inner,
          );
        },
        home: content,
      ),
    ),
  );

  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }

  final termViewFinder = find.byType(TerminalView);
  expect(termViewFinder, findsOneWidget);
  _writeRealisticTerminalOutput(tester.widget<TerminalView>(termViewFinder).terminal);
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
    await tester.pump(const Duration(milliseconds: 300));
    ctrl.dismissToast();
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pump(const Duration(milliseconds: 450));
  }
}

void _assertTabCapsules(
  WidgetTester tester, {
  required Brightness brightness,
  required _A11yMode a11yMode,
  required GrassBagGlassTier requestedTier,
  required GrassBagTokens expectedTokens,
  bool disableAnimations = false,
  bool includeSecondTab = true,
  required String label,
}) {
  final effectiveSolid = a11yMode != _A11yMode.normal ||
      requestedTier == GrassBagGlassTier.solid;
  final highContrast = a11yMode == _A11yMode.highContrast;

  final entries = includeSecondTab
      ? <(String, bool)>[('bash', false), ('bash #2', true)]
      : <(String, bool)>[('bash', true)];
  for (final entry in entries) {
    final title = entry.$1;
    final active = entry.$2;
    final titleFinder = find.text(title);
    expect(titleFinder, findsOneWidget, reason: '$label: tab "$title" missing');

    final pillFinder = find.ancestor(
      of: titleFinder,
      matching: find.byType(AnimatedContainer),
    );
    expect(pillFinder, findsAtLeastNWidgets(1), reason: '$label: tab AnimatedContainer missing');
    final pill = tester.widget<AnimatedContainer>(pillFinder.first);
    if (disableAnimations) {
      expect(
        pill.duration,
        Duration.zero,
        reason: '$label: tab duration must be zero when disableAnimations=true',
      );
    }

    final dec = pill.decoration;
    expect(dec, isA<BoxDecoration>(), reason: '$label: tab must use BoxDecoration');
    final boxDec = dec! as BoxDecoration;
    expect(boxDec.gradient, isNull, reason: '$label: no diagonal/plastic gradient on tab');
    expect(boxDec.boxShadow ?? const <BoxShadow>[], isEmpty, reason: '$label: no heavy shadow on tab');
    expect(boxDec.color, isNotNull, reason: '$label: tab fill color must be set');

    final rims = find
        .ancestor(of: pillFinder.first, matching: find.byType(CustomPaint))
        .evaluate()
        .map((e) => (e.widget as CustomPaint).foregroundPainter)
        .whereType<GrassBagFresnelRimPainter>()
        .toList();

    if (effectiveSolid) {
      expect(
        boxDec.color!.a,
        closeTo(1.0, 1e-6),
        reason: '$label ($title): solid/RT/HC tab fill must be fully opaque, got ${boxDec.color}',
      );
      expect(
        rims,
        isEmpty,
        reason: '$label ($title): solid/RT/HC tab must disable Fresnel rim painter',
      );
      expect(
        boxDec.border,
        isA<Border>(),
        reason: '$label ($title): solid/RT/HC tab must have crisp border',
      );
      final border = boxDec.border! as Border;
      if (highContrast) {
        expect(
          border.top.width,
          closeTo(1.0, 1e-6),
          reason: '$label ($title): highContrast tab border must be 1.0px',
        );
        expect(
          border.top.color,
          active ? expectedTokens.primary : expectedTokens.sepStrong,
          reason: '$label ($title): highContrast tab border must use semantic token',
        );
      } else {
        expect(border.top.width, lessThanOrEqualTo(0.65));
      }
    } else {
      expect(
        boxDec.color!.a,
        lessThan(1.0),
        reason: '$label ($title): normal glass tab should remain translucent',
      );
      expect(
        rims,
        isNotEmpty,
        reason: '$label ($title): normal glass tab must paint Fresnel rim',
      );
      expect(rims.first.paintTopSheen, isFalse);
      expect(rims.first.strokeWidth ?? 1.0, lessThanOrEqualTo(0.70));
      expect(boxDec.border, isNull);
    }

    if (!active && a11yMode == _A11yMode.reduceTransparency && brightness == Brightness.light) {
      final c = boxDec.color!;
      final r = (c.r * 255).round();
      final g = (c.g * 255).round();
      final b = (c.b * 255).round();
      expect(
        r == g && g == b,
        isTrue,
        reason: '$label: light reduceTransparency inactive tab must be pure neutral opaque solid, got $c',
      );
    }
  }
}

void _assertExtraKeysTray(
  WidgetTester tester, {
  required _A11yMode a11yMode,
  required GrassBagGlassTier requestedTier,
  required GrassBagTokens expectedDarkTokens,
  bool disableAnimations = false,
  required String label,
}) {
  final trayFinder = find.byKey(const ValueKey('term-extra-keys-tray'));
  expect(trayFinder, findsOneWidget, reason: '$label: extra keys tray missing');
  final tray = tester.widget<AnimatedContainer>(trayFinder);
  if (disableAnimations) {
    expect(
      tray.duration,
      Duration.zero,
      reason: '$label: tray duration must be zero when disableAnimations=true',
    );
  }
  final dec = tray.decoration;
  expect(dec, isA<BoxDecoration>());
  final boxDec = dec! as BoxDecoration;

  final effectiveSolid = a11yMode != _A11yMode.normal ||
      requestedTier == GrassBagGlassTier.solid;
  final highContrast = a11yMode == _A11yMode.highContrast;

  final topSheenHairline = find.descendant(
    of: trayFinder,
    matching: find.byWidgetPredicate((w) {
      if (w is! Positioned) return false;
      return w.top == 0 && w.left == 0 && w.right == 0 && w.height == 0.5;
    }),
  );

  if (effectiveSolid) {
    expect(
      boxDec.gradient,
      isNull,
      reason: '$label: solid/RT/HC tray must remove translucent gradient',
    );
    expect(boxDec.color, isNotNull, reason: '$label: solid/RT/HC tray needs opaque color');
    expect(
      boxDec.color!.a,
      closeTo(1.0, 1e-6),
      reason: '$label: solid/RT/HC tray color must be opaque, got ${boxDec.color}',
    );
    expect(
      topSheenHairline,
      findsNothing,
      reason: '$label: solid/RT/HC tray must hide specular top hairline',
    );
    expect(boxDec.border, isA<Border>());
    final border = boxDec.border! as Border;
    if (highContrast) {
      expect(
        border.top.width,
        closeTo(1.0, 1e-6),
        reason: '$label: highContrast tray top border must be 1.0px',
      );
      expect(
        border.top.color,
        expectedDarkTokens.sepStrong,
        reason: '$label: highContrast tray border must use semantic sepStrong token',
      );
    } else {
      expect(border.top.width, lessThanOrEqualTo(0.65));
    }
  } else {
    expect(
      boxDec.gradient,
      isA<LinearGradient>(),
      reason: '$label: normal glass tray retains subtle liquid glass gradient',
    );
    expect(
      topSheenHairline,
      findsOneWidget,
      reason: '$label: normal glass tray keeps 0.5px top specular hairline',
    );
  }
}

void _assertKeycap(
  WidgetTester tester, {
  required _A11yMode a11yMode,
  required GrassBagGlassTier requestedTier,
  required GrassBagTokens expectedDarkTokens,
  required ValueKey<String> keycapKey,
  required bool activeOrLocked,
  required String label,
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
  expect(dec!.gradient, isNull, reason: '$label: keycap must not use gradient');
  expect(dec.color, isNotNull);

  final shape = dec.shape as RoundedSuperellipseBorder;
  final rims = find
      .descendant(of: keyFinder, matching: find.byType(CustomPaint))
      .evaluate()
      .map((e) => (e.widget as CustomPaint).foregroundPainter)
      .whereType<GrassBagFresnelRimPainter>()
      .toList();

  final effectiveSolid = a11yMode != _A11yMode.normal ||
      requestedTier == GrassBagGlassTier.solid;
  final highContrast = a11yMode == _A11yMode.highContrast;

  if (effectiveSolid) {
    expect(
      dec.color!.a,
      closeTo(1.0, 1e-6),
      reason: '$label: solid/RT/HC keycap fill must be fully opaque, got ${dec.color}',
    );
    expect(
      rims,
      isEmpty,
      reason: '$label: solid/RT/HC keycap must disable Fresnel rim painter',
    );
    if (highContrast) {
      expect(
        shape.side.width,
        closeTo(1.0, 1e-6),
        reason: '$label: highContrast keycap border must be 1.0px',
      );
      expect(
        shape.side.color,
        activeOrLocked ? expectedDarkTokens.primary : expectedDarkTokens.sepStrong,
        reason: '$label: highContrast keycap border must use semantic token',
      );
    } else {
      expect(shape.side, isNot(BorderSide.none));
      expect(shape.side.width, lessThanOrEqualTo(0.80));
    }
  } else {
    expect(
      dec.color!.a,
      lessThan(1.0),
      reason: '$label: normal glass keycap fill should be translucent',
    );
    expect(
      rims,
      isNotEmpty,
      reason: '$label: normal glass keycap must paint Fresnel rim',
    );
    expect(rims.first.paintTopSheen, isFalse);
    expect(shape.side, BorderSide.none);
  }
}

void main() {
  final captureDir = Platform.environment['GB_R41_B1_CAPTURE_DIR']?.trim() ?? '';
  final captureStage =
      Platform.environment['GB_R41_B1_CAPTURE_STAGE']?.trim() ?? '';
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

  testWidgets('preserves floating liquid glass header across modes', (tester) async {
    await _pumpTerminalHarness(
      tester,
      brightness: Brightness.dark,
      requestedTier: GrassBagGlassTier.liquid,
      a11yMode: _A11yMode.normal,
    );
    expect(tester.takeException(), isNull);
    expect(find.byType(GrassBagGlassPage), findsOneWidget);
    expect(find.byType(GrassBagGlassCircleButton), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  for (final brightness in Brightness.values) {
    for (final a11yMode in _A11yMode.values) {
      final label = '${brightness.name}/${a11yMode.slug}';
      testWidgets('R41-B1 terminal glass a11y ($label)', (tester) async {
        if (captureDir.isNotEmpty) {
          await tester.runAsync(_loadRealMacOsFontsIfPresent);
        }
        final boundaryKey = captureDir.isNotEmpty ? GlobalKey() : null;
        await _pumpTerminalHarness(
          tester,
          brightness: brightness,
          requestedTier: GrassBagGlassTier.liquid,
          a11yMode: a11yMode,
          boundaryKey: boundaryKey,
        );
        expect(tester.takeException(), isNull);

        if (verifyPolish) {
          final highContrast = a11yMode == _A11yMode.highContrast;
          final expectedTokens = GrassBagTokens.resolve(
            GrassBagAccent.teal,
            brightness,
            highContrast: highContrast,
          );
          final expectedDarkTokens = GrassBagTokens.resolve(
            GrassBagAccent.teal,
            Brightness.dark,
            highContrast: highContrast,
          );
          _assertTabCapsules(
            tester,
            brightness: brightness,
            a11yMode: a11yMode,
            requestedTier: GrassBagGlassTier.liquid,
            expectedTokens: expectedTokens,
            label: label,
          );
          _assertExtraKeysTray(
            tester,
            a11yMode: a11yMode,
            requestedTier: GrassBagGlassTier.liquid,
            expectedDarkTokens: expectedDarkTokens,
            label: label,
          );
          _assertKeycap(
            tester,
            a11yMode: a11yMode,
            requestedTier: GrassBagGlassTier.liquid,
            expectedDarkTokens: expectedDarkTokens,
            keycapKey: const ValueKey('term-extra-key-ctrl'),
            activeOrLocked: true,
            label: '$label (ctrl-locked)',
          );
          _assertKeycap(
            tester,
            a11yMode: a11yMode,
            requestedTier: GrassBagGlassTier.liquid,
            expectedDarkTokens: expectedDarkTokens,
            keycapKey: const ValueKey('term-extra-key-alt'),
            activeOrLocked: false,
            label: '$label (alt-default)',
          );
        }

        if (captureDir.isNotEmpty && boundaryKey != null) {
          final prefix = captureStage.isNotEmpty ? '${captureStage}_' : '';
          await _captureBoundaryPng(
            tester,
            boundaryKey,
            '$captureDir/${prefix}terminal_${brightness.name}_${a11yMode.slug}.png',
          );
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      });
    }
  }

  testWidgets('R41-B1 honors disableAnimations + frosted tier + unscoped fallback',
      (tester) async {
    if (!verifyPolish) return;
    // Note: addSecondTab/lockCtrl emit transient GrassBagToastOverlay toasts whose
    // shared _ToastPositionedHost calls setState synchronously on exit when
    // disableAnimations=true (pre-existing issue in grassbag_sheets.dart outside scope).
    await _pumpTerminalHarness(
      tester,
      brightness: Brightness.dark,
      requestedTier: GrassBagGlassTier.frosted,
      a11yMode: _A11yMode.reduceTransparency,
      disableAnimations: true,
      wrapGlassTierScope: false,
      addSecondTab: false,
      lockCtrl: false,
    );
    expect(tester.takeException(), isNull);
    final expectedTokens = GrassBagTokens.resolve(
      GrassBagAccent.teal,
      Brightness.dark,
    );
    final expectedDarkTokens = expectedTokens;
    _assertTabCapsules(
      tester,
      brightness: Brightness.dark,
      a11yMode: _A11yMode.reduceTransparency,
      requestedTier: GrassBagGlassTier.frosted,
      expectedTokens: expectedTokens,
      disableAnimations: true,
      includeSecondTab: false,
      label: 'frosted/RT/disableAnim',
    );
    _assertExtraKeysTray(
      tester,
      a11yMode: _A11yMode.reduceTransparency,
      requestedTier: GrassBagGlassTier.frosted,
      expectedDarkTokens: expectedDarkTokens,
      disableAnimations: true,
      label: 'frosted/RT/disableAnim',
    );
    _assertKeycap(
      tester,
      a11yMode: _A11yMode.reduceTransparency,
      requestedTier: GrassBagGlassTier.frosted,
      expectedDarkTokens: expectedDarkTokens,
      keycapKey: const ValueKey('term-extra-key-ctrl'),
      activeOrLocked: false,
      label: 'frosted/RT/disableAnim (ctrl)',
    );
    _assertKeycap(
      tester,
      a11yMode: _A11yMode.reduceTransparency,
      requestedTier: GrassBagGlassTier.frosted,
      expectedDarkTokens: expectedDarkTokens,
      keycapKey: const ValueKey('term-extra-key-alt'),
      activeOrLocked: false,
      label: 'frosted/RT/disableAnim (alt)',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });
}
