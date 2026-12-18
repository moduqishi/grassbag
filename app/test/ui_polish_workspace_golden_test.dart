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
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/detail/session_detail_page.dart';
import 'package:grassbag/ui/terminal/terminal_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  const sansWithCjk = [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ];
  await loadFamilyWithCjk('Roboto', sansWithCjk);
  await loadFamilyWithCjk('.AppleSystemUIFont', sansWithCjk);
  await loadFamilyWithCjk('CupertinoSystemText', sansWithCjk);
  await loadFamilyWithCjk('CupertinoSystemDisplay', sansWithCjk);
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('SF Mono', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('Menlo', '/System/Library/Fonts/Menlo.ttc');
  // xterm TerminalStyle uses fallback ['SF Mono', 'Menlo', 'Monaco', ...]; map CJK onto
  // 'Monaco' in headless tests so xterm renders real Chinese glyphs instead of tofu boxes.
  await loadSingle('Monaco', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle('ArialUnicode', '/System/Library/Fonts/Supplemental/Arial Unicode.ttf');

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
                await loadSingle('packages/cupertino_icons/CupertinoIcons', ttf.path);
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

const String _kSampleUnifiedDiffMain = '''
@@ -42,7 +42,10 @@ class _UnifiedDiffCodeBoxState
   final double fontSize = 12.0;
-  final double lineHeight = 1.42;
-  final bool showLineGutter = false;
+  final double lineHeight = 1.52;
+  final bool showDualGutter = true;
+  final StrutStyle codeStrut = const StrutStyle(fontSize: 12.0, height: 1.52, forceStrutHeight: true);
   final Color surface = tokens.codeBg;
@@ -118,5 +121,7 @@ Widget buildDiffViewport(BuildContext context)
   return SelectionArea(
-    child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: rawRows),
+    child: _DualGutterDiffViewport(oldDigits: oldDigits, newDigits: newDigits, rows: parsedRows),
+    // Smooth horizontal scroll while old|new gutter stays pinned with 0.0px drift
   );
''';

const String _kSampleUnifiedDiffSecondary = '''
@@ -18,4 +18,6 @@ final class BreadcrumbPathRail
-  return SingleChildScrollView(scrollDirection: Axis.horizontal, child: crumbs);
+  return ShaderMask(
+    blendMode: BlendMode.dstIn,
+    child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: crumbs),
+  );
''';

void _seedWorkspaceState(GrassBagController ctrl) {
  const session = ChatSessionItem(
    id: 'sess-u3-showcase',
    title: '工作区液态玻璃精修',
    group: '今天',
    cwd: '/Users/dev/projects/grassbag',
  );
  ctrl.state = ctrl.state.copyWith(
    connectionPhase: ConnectionPhase.connected,
    glassTier: GrassBagGlassTier.frosted,
    sessions: [session],
    activeSessionId: session.id,
    activeWorkspace: '/Users/dev/projects/grassbag',
    workspaceCurrentPath: 'app/lib/ui/detail/workspace_inspector/diff_viewer',
    workspaceFiles: const [
      WorkspaceFileNode(
        name: 'session_detail_page.dart',
        path: 'app/lib/ui/detail/session_detail_page.dart',
        isDir: false,
        subtitle: '218 KB · Dart',
      ),
      WorkspaceFileNode(
        name: 'terminal_page.dart',
        path: 'app/lib/ui/terminal/terminal_page.dart',
        isDir: false,
        subtitle: '182 KB · Dart',
      ),
      WorkspaceFileNode(
        name: 'diff_gutter_metrics.dart',
        path: 'app/lib/ui/detail/workspace_inspector/diff_viewer/diff_gutter_metrics.dart',
        isDir: false,
        subtitle: '4.2 KB · Dart',
      ),
    ],
    workspaceDiffs: const [
      WorkspaceDiffRecord(
        path: 'app/lib/ui/detail/session_detail_page.dart',
        summary: '修改',
        added: 18,
        removed: 6,
        unifiedDiff: _kSampleUnifiedDiffMain,
      ),
      WorkspaceDiffRecord(
        path: 'app/lib/ui/detail/workspace_inspector/diff_viewer/diff_gutter_metrics.dart',
        summary: '新增',
        added: 42,
        removed: 0,
        unifiedDiff: _kSampleUnifiedDiffSecondary,
      ),
    ],
  );
}

ThemeData _buildTestTheme(Brightness brightness) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final base = tokens.toMaterialTheme();
  final applied = base.textTheme.apply(
    fontFamily: 'Roboto',
    fontFamilyFallback: _kFallbackFamilies,
  );
  return base.copyWith(
    textTheme: applied.copyWith(
      // GrassBagFilterChip builds an AnimatedDefaultTextStyle using labelMedium.fontFamily
      // without inheriting DefaultTextStyle's fontFamilyFallback; point it at HiraginoSansGB
      // so CJK + Latin chip labels render with real glyphs instead of Ahem boxes in tests.
      labelMedium: applied.labelMedium?.copyWith(fontFamily: 'HiraginoSansGB'),
    ),
  );
}

Future<ProviderContainer> _pumpWorkspaceDiffAndBreadcrumbScene(
  WidgetTester tester, {
  required Brightness brightness,
  required GlobalKey boundaryKey,
}) async {
  const logicalSize = Size(390, 1260);
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = Size(logicalSize.width * 2.0, logicalSize.height * 2.0);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final container = ProviderContainer();
  addTearDown(container.dispose);
  _seedWorkspaceState(container.read(appProvider.notifier));

  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _buildTestTheme(brightness),
        home: DefaultTextStyle.merge(
          style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
          child: RepaintBoundary(
            key: boundaryKey,
            child: ColoredBox(
              color: tokens.bgSolid,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Upper showcase: Files tab (PR #44 Liquid Glass header + segmented bar +
                  // deep overflowing breadcrumb path bar with pure Alpha edge fade + file list)
                  SizedBox(
                    height: 510,
                    child: ClipRect(
                      child: SessionDetailContent(
                        isTabletPane: false,
                        initialTab: 0,
                        onOpenTerminal: () {},
                        onOpenWebUi: () {},
                        onOpenHostDetail: (_) {},
                      ),
                    ),
                  ),
                  Divider(
                    height: 1,
                    thickness: 0.5,
                    color: tokens.sep,
                  ),
                  // Lower showcase: Diffs tab (Unified Diff dual line-number gutter +
                  // semantic color rail + ice-blue glass hunk capsule + horizontal scroll)
                  Expanded(
                    child: ClipRect(
                      child: OverflowBox(
                        alignment: Alignment.bottomCenter,
                        minHeight: 855,
                        maxHeight: 855,
                        child: Scaffold(
                          backgroundColor: Colors.transparent,
                          body: SessionDetailContent(
                            isTabletPane: true,
                            paneWidth: 390,
                            initialTab: 1,
                            onOpenTerminal: () {},
                            onOpenWebUi: () {},
                            onOpenHostDetail: (_) {},
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );

  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
  // Scroll the breadcrumb bar mid-way to show overflow & leaf directory clearly.
  final upperScrollViews = find.descendant(
    of: find.byWidgetPredicate((w) => w is SessionDetailContent && !w.isTabletPane),
    matching: find.byType(SingleChildScrollView),
  );
  for (final e in upperScrollViews.evaluate()) {
    final sv = e.widget as SingleChildScrollView;
    if (sv.scrollDirection == Axis.horizontal && sv.controller != null && sv.controller!.hasClients) {
      final maxExt = sv.controller!.position.maxScrollExtent;
      if (maxExt > 0) {
        sv.controller!.jumpTo(maxExt);
      }
    }
  }
  // Scroll the lower Diffs tab past the telemetry & segmented bar so the scope bar and
  // multi-hunk Unified Diff cards sit cleanly right at the top of the lower showcase.
  final lowerScrollables = find.descendant(
    of: find.byWidgetPredicate((w) => w is SessionDetailContent && w.isTabletPane),
    matching: find.byType(ListView),
  );
  if (lowerScrollables.evaluate().isNotEmpty) {
    final lv = tester.widget<ListView>(lowerScrollables.first);
    lv.controller?.jumpTo(164);
    await tester.pump(const Duration(milliseconds: 60));
  }

  return container;
}

Future<ProviderContainer> _pumpTerminalScene(
  WidgetTester tester, {
  required GlobalKey boundaryKey,
}) async {
  const logicalSize = Size(390, 844);
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = Size(logicalSize.width * 2.0, logicalSize.height * 2.0);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final container = ProviderContainer();
  addTearDown(container.dispose);
  final ctrl = container.read(appProvider.notifier);
  ctrl.state = ctrl.state.copyWith(
    glassTier: GrassBagGlassTier.frosted,
    activeWorkspace: '/Users/dev/projects/grassbag',
  );

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _buildTestTheme(Brightness.dark),
        home: DefaultTextStyle.merge(
          style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
          child: RepaintBoundary(
            key: boundaryKey,
            child: const TerminalPage(),
          ),
        ),
      ),
    ),
  );

  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }

  // Expand to 2-row compact extra-keys dock so Esc / Tab / Ctrl• / Alt / ^C / ↑↓←→ / symbols
  // are all showcased simultaneously at 390pt width, and activate Ctrl once (`Ctrl•`).
  final toggleTwoRow = find.byKey(const ValueKey('term-toggle-two-row-keys'));
  expect(toggleTwoRow, findsOneWidget);
  await tester.tap(toggleTwoRow);
  await tester.pump(const Duration(milliseconds: 220));

  final ctrlKey = find.byKey(const ValueKey('term-extra-key-ctrl'));
  expect(ctrlKey, findsOneWidget);
  await tester.tap(ctrlKey);
  await tester.pump(const Duration(milliseconds: 120));
  expect(find.descendant(of: ctrlKey, matching: find.text('Ctrl•')), findsOneWidget);

  return container;
}

void main() {
  final captureDir = Platform.environment['GB_U3_CAPTURE_DIR']?.trim() ?? '';
  final captureStage = Platform.environment['GB_U3_CAPTURE_STAGE']?.trim() ?? '';
  final verifyUpgradedUi = captureStage != 'before';

  const nativeEventsChannel = MethodChannel('dev.grassbag/native_events');
  const nativeBridgeChannel = MethodChannel('dev.grassbag/native');

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeEventsChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeBridgeChannel, null);
  });

  testWidgets(
    'U3 workspace diff gutter, breadcrumb alpha fade & terminal glass keycaps golden capture and verification',
    (tester) async {
      if (captureDir.isNotEmpty) {
        await tester.runAsync(_loadRealMacOsFontsIfPresent);
      }

      // 1. Light 390pt: Breadcrumbs + Unified Diff
      final diffLightKey = GlobalKey();
      await _pumpWorkspaceDiffAndBreadcrumbScene(
        tester,
        brightness: Brightness.light,
        boundaryKey: diffLightKey,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('diff_viewer'), findsAtLeastNWidgets(1));
      expect(find.text('session_detail_page.dart'), findsAtLeastNWidgets(1));

      if (verifyUpgradedUi) {
        // Verify pure Alpha ShaderMask on breadcrumb scroller
        final maskFinder = find.byKey(const ValueKey('workspace-breadcrumb-alpha-mask'));
        expect(maskFinder, findsOneWidget);
        final mask = tester.widget<ShaderMask>(maskFinder);
        expect(mask.blendMode, BlendMode.dstIn);
        expect(
          find.byKey(const ValueKey('workspace-breadcrumb-active-capsule')),
          findsOneWidget,
        );

        // Verify Unified Diff dual line-number gutter, 12.0/1.52 + tabularFigures, semantic rail & hunk pill
        expect(find.byKey(const ValueKey('diff-dual-gutter-column')), findsAtLeastNWidgets(1));
        expect(find.byKey(const ValueKey('diff-hunk-capsule-0')), findsAtLeastNWidgets(1));
        final oldNumFinder = find.byKey(const ValueKey('diff-gutter-old-43'));
        expect(oldNumFinder, findsOneWidget);
        final oldNumText = tester.widget<Text>(oldNumFinder);
        expect(oldNumText.style?.fontSize, 12.0);
        expect(oldNumText.style?.height, 1.52);
        expect(
          oldNumText.style?.fontFeatures,
          contains(const FontFeature.tabularFigures()),
        );
        expect(oldNumText.strutStyle?.forceStrutHeight, isTrue);
        expect(find.byKey(const ValueKey('diff-semantic-rail-add')), findsAtLeastNWidgets(1));
        expect(find.byKey(const ValueKey('diff-semantic-rail-del')), findsAtLeastNWidgets(1));
      }

      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(tester, diffLightKey, '$captureDir/diff_light.png');
      }

      // 2. Dark 390pt: Breadcrumbs + Unified Diff
      final diffDarkKey = GlobalKey();
      await _pumpWorkspaceDiffAndBreadcrumbScene(
        tester,
        brightness: Brightness.dark,
        boundaryKey: diffDarkKey,
      );
      expect(tester.takeException(), isNull);
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(tester, diffDarkKey, '$captureDir/diff_dark.png');
      }

      // 3. Dark 390pt: Terminal Liquid Glass Extra-Keys Bar with Ctrl active
      final termDarkKey = GlobalKey();
      await _pumpTerminalScene(
        tester,
        boundaryKey: termDarkKey,
      );
      expect(tester.takeException(), isNull);
      if (verifyUpgradedUi) {
        final termMaskFinder = find.byKey(const ValueKey('term-extra-keys-alpha-mask'));
        expect(termMaskFinder, findsOneWidget);
        final termMask = tester.widget<ShaderMask>(termMaskFinder);
        expect(termMask.blendMode, BlendMode.dstIn);
        expect(find.byKey(const ValueKey('term-extra-keys-tray')), findsOneWidget);
      }
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(tester, termDarkKey, '$captureDir/terminal_dark.png');
      }

      // Also verify Ctrl long-press lock + tap clear + two-row toggle still work identically
      final ctrlKey = find.byKey(const ValueKey('term-extra-key-ctrl'));
      await tester.tap(ctrlKey); // Ctrl• -> Ctrl
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.descendant(of: ctrlKey, matching: find.text('Ctrl')), findsOneWidget);

      await tester.longPress(ctrlKey); // Ctrl -> CTRL (locked)
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.descendant(of: ctrlKey, matching: find.text('CTRL')), findsOneWidget);

      final toggleTwoRow = find.byKey(const ValueKey('term-toggle-two-row-keys'));
      expect(toggleTwoRow, findsOneWidget);
      await tester.tap(toggleTwoRow); // Back to single-row mode
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('粘贴'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 4));
    },
  );
}
