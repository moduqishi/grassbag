import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';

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

  // Load Latin sans & mono into primary families, and CJK into dedicated fallback
  // families so Skia resolves Latin from SF Pro / SF Mono and CJK without tofu boxes.
  await loadSingle('Roboto', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('.AppleSystemUIFont', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemText', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemDisplay', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle('ArialUnicode', '/System/Library/Fonts/Supplemental/Arial Unicode.ttf');

  // Resolve cupertino_icons font from .dart_tool/package_config.json.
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

  // Resolve MaterialIcons font from Flutter SDK if present.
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

String _sampleDartCode({required int lineCount}) {
  final lines = <String>[
    "import 'dart:math' as math;",
    "import 'package:flutter/material.dart';",
    '',
    '/// Compute unified baseline metrics for gutter and code body.',
    'class CodeLineMetrics {',
    '  const CodeLineMetrics({',
    '    this.fontSize = 12.0,',
    '    this.lineHeight = 1.52,',
    '  });',
    '',
    '  final double fontSize;',
    '  final double lineHeight;',
    '',
    '  double get singleLinePx => fontSize * lineHeight;',
    '',
    '  double offsetAtLine(int lineIndex) {',
    '    final clamped = math.max(0, lineIndex);',
    '    return clamped * singleLinePx;',
    '  }',
    '',
    '  bool verifyZeroDrift(CodeLineMetrics gutter, int lines) {',
    '    final delta = (offsetAtLine(lines) - gutter.offsetAtLine(lines)).abs();',
    '    return delta < 0.01; // zero drift after 25 lines',
    '  }',
    '}',
  ];
  var extra = 1;
  while (lines.length < lineCount) {
    lines.add('  // extra diagnostic line #$extra -> aligned at ${lines.length + 1}');
    extra++;
  }
  return lines.take(lineCount).join('\n');
}

NormalizedTurn _buildToolsShowcaseTurn({required String idSuffix}) {
  return NormalizedTurn(
    turnId: 'u1-tools-$idSuffix',
    status: 'streaming',
    userMessage: const NormalizedUserMessage(
      id: 'u1-msg-1',
      text: '请修复代码块 25 行后的行号漂移问题，并打磨窄屏工具卡片、错误恢复卡片与暗色气泡层次。',
    ),
    steps: const [
      ToolStep(
        callId: 'u1-step-run',
        name: 'bash',
        title: 'flutter test test/ui_polish_chat_golden_test.dart --reporter expanded',
        status: 'running',
        summary: '',
      ),
      ToolStep(
        callId: 'u1-step-edit',
        name: 'edit_file',
        title: 'app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: '+48 -14',
        durationMs: 380,
      ),
      ToolStep(
        callId: 'u1-step-err',
        name: 'bash',
        title: 'dart analyze lib/ui/chat/turn_process_widget.dart',
        status: 'error',
        summary: 'exit 1 · line 15230: gutter height mismatch (17.47px vs 18.24px)',
        durationMs: 1240,
      ),
    ],
    assistantText: '',
  );
}

NormalizedTurn _buildCodeShowcaseTurn({
  required String idSuffix,
  required int dartLineCount,
  bool includeExtraLangs = false,
}) {
  final codeBuf = StringBuffer()
    ..writeln('```dart')
    ..writeln(_sampleDartCode(lineCount: dartLineCount))
    ..writeln('```');
  if (includeExtraLangs) {
    codeBuf
      ..writeln()
      ..writeln('```typescript')
      ..writeln('export function formatDuration(ms: number): string {')
      ..writeln('  return ms < 1000 ? `\${ms}ms` : `\${(ms / 1000).toFixed(1)}s`;')
      ..writeln('}')
      ..writeln('```')
      ..writeln()
      ..writeln('```bash')
      ..writeln('flutter analyze lib/ui/chat/turn_process_widget.dart')
      ..writeln('flutter test test/ui_polish_chat_golden_test.dart')
      ..writeln('```');
  }
  return NormalizedTurn(
    turnId: 'u1-code-$idSuffix',
    status: 'completed',
    userMessage: null,
    steps: const [],
    assistantText: codeBuf.toString().trim(),
  );
}

NormalizedTurn _buildErrorShowcaseTurn({required String idSuffix}) {
  return NormalizedTurn(
    turnId: 'u1-err-$idSuffix',
    status: 'error',
    errorCode: 'ERR_UPSTREAM_502',
    errorMessage:
        'Upstream gateway timeout while streaming completion chunks from inference worker '
        '(HTTP 502 Bad Gateway at lib/net/stream_client.dart:142).',
    userMessage: null,
    steps: const [],
    assistantText: '',
  );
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

Future<ProviderContainer> _pumpShowcaseScene(
  WidgetTester tester, {
  required Brightness brightness,
  required Size logicalSize,
  required GlobalKey boundaryKey,
  required bool wideSplit,
  required String suffix,
  bool expandErrorDetail = true,
}) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = Size(logicalSize.width * 2.0, logicalSize.height * 2.0);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final container = ProviderContainer();
  addTearDown(container.dispose);
  final ctrl = container.read(appProvider.notifier);

  final toolsTurn = _buildToolsShowcaseTurn(idSuffix: suffix);
  final codeTurn = _buildCodeShowcaseTurn(
    idSuffix: suffix,
    dartLineCount: wideSplit ? 25 : 44,
    includeExtraLangs: wideSplit,
  );
  final errorTurn = _buildErrorShowcaseTurn(idSuffix: suffix);

  // Open the process block so Running / Success / Failed tool cards are immediately visible.
  ctrl.toggleTurnProcessFor(toolsTurn.stableKey, currentlyOpen: false);

  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final theme = baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: _kFallbackFamilies,
    ),
  );

  final Widget stageBody;
  if (wideSplit) {
    // iPad 1180x820 wide split: Left = User bubble + Tool cards + Error recovery;
    // Right = 25-line expanded Dart code block (line numbers ON) + TypeScript & Bash blocks!
    stageBody = Padding(
      padding: const EdgeInsets.fromLTRB(22, 16, 22, 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 10,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TurnView(
                  turn: toolsTurn,
                  isLastTurn: false,
                  onOpenTerminal: () {},
                  onOpenHostSettings: () {},
                ),
                const SizedBox(height: 8),
                TurnView(
                  turn: errorTurn,
                  isLastTurn: true,
                  onOpenTerminal: () {},
                  onOpenHostSettings: () {},
                ),
              ],
            ),
          ),
          const SizedBox(width: 20),
          Expanded(
            flex: 11,
            child: TurnView(
              turn: codeTurn,
              isLastTurn: true,
              onOpenTerminal: () {},
              onOpenHostSettings: () {},
            ),
          ),
        ],
      ),
    );
  } else {
    // Phone 390px narrow column: User bubble + Running/Success/Failed tool cards +
    // 44-line Dart code block (collapsed to 24 lines with line numbers 1..24) + Error recovery card!
    stageBody = Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TurnView(
            turn: toolsTurn,
            isLastTurn: false,
            onOpenTerminal: () {},
            onOpenHostSettings: () {},
          ),
          const SizedBox(height: 4),
          TurnView(
            turn: codeTurn,
            isLastTurn: false,
            onOpenTerminal: () {},
            onOpenHostSettings: () {},
          ),
          const SizedBox(height: 6),
          TurnView(
            turn: errorTurn,
            isLastTurn: true,
            onOpenTerminal: () {},
            onOpenHostSettings: () {},
          ),
        ],
      ),
    );
  }

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        home: DefaultTextStyle.merge(
          style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
          child: RepaintBoundary(
            key: boundaryKey,
            child: Scaffold(
              backgroundColor: tokens.bgSolid,
              body: Stack(
                fit: StackFit.expand,
                children: [
                  const Positioned.fill(child: GrassBagCanvasBackground()),
                  SingleChildScrollView(
                    physics: const NeverScrollableScrollPhysics(),
                    child: stageBody,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );

  // Pump fixed frames (running tool step animates continuously, so avoid pumpAndSettle).
  await tester.pump(const Duration(milliseconds: 220));
  await tester.pump(const Duration(milliseconds: 220));

  // Turn ON line numbers on the first (Dart) code block so line 1..24 / 1..25 alignment is visible.
  final hashToggle = find.text('#');
  expect(hashToggle, findsAtLeastNWidgets(1));
  await tester.tap(hashToggle.first, warnIfMissed: false);
  await tester.pump(const Duration(milliseconds: 140));
  expect(find.byTooltip('隐藏行号'), findsAtLeastNWidgets(1));

  // Expand technical details on the error recovery card so the recessed log well is also visible.
  if (expandErrorDetail) {
    final techBtn = find.text('技术详情');
    if (techBtn.evaluate().isNotEmpty) {
      await tester.tap(techBtn.first, warnIfMissed: false);
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }
  }

  await tester.pump(const Duration(milliseconds: 50));
  return container;
}

void main() {
  final captureDir = Platform.environment['GB_U1_CAPTURE_DIR']?.trim() ?? '';
  final captureStage = Platform.environment['GB_U1_CAPTURE_STAGE']?.trim() ?? '';
  final verifyUpgradedUi = captureStage != 'before';

  testWidgets(
    'U1 chat stage golden capture and visual invariant verification (phone_light, phone_dark, ipad_dark)',
    (tester) async {
      if (captureDir.isNotEmpty) {
        await tester.runAsync(_loadRealMacOsFontsIfPresent);
      }

      // 1. Phone Light (390px narrow screen, full showcase height so zero clipping)
      final phoneLightKey = GlobalKey();
      await _pumpShowcaseScene(
        tester,
        brightness: Brightness.light,
        logicalSize: const Size(390, 1360),
        boundaryKey: phoneLightKey,
        wideSplit: false,
        suffix: 'phone-light',
      );
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('tool-quick-diff-app/lib/ui/chat/turn_process_widget.dart')),
        findsOneWidget,
      );
      expect(find.textContaining('展开剩余 20 行'), findsOneWidget);
      if (verifyUpgradedUi) {
        // Verify exact code/gutter baseline alignment (12.0 / 1.52) with tabularFigures.
        final gutterTextFinder = find.byKey(const ValueKey('code-line-number-gutter'));
        expect(gutterTextFinder, findsOneWidget);
        final gutterText = tester.widget<Text>(gutterTextFinder);
        expect(gutterText.style?.fontSize, 12.0);
        expect(gutterText.style?.height, 1.52);
        expect(
          gutterText.style?.fontFeatures,
          contains(const FontFeature.tabularFigures()),
        );
        expect(find.byKey(const ValueKey('code-lang-pill-dart')), findsOneWidget);
        expect(find.byKey(const ValueKey('code-collapsed-expand-pill')), findsOneWidget);

        // Verify semantic left light rail on tool cards.
        expect(find.byKey(const ValueKey('tool-rail-u1-step-run')), findsOneWidget);
        expect(find.byKey(const ValueKey('tool-rail-u1-step-edit')), findsOneWidget);
        expect(find.byKey(const ValueKey('tool-rail-u1-step-err')), findsOneWidget);

        // Verify error recovery card high-contrast body (t.text) & monospace error code pill.
        final lightTokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
        final errBodyFinder = find.byKey(const ValueKey('error-card-primary-body'));
        expect(errBodyFinder, findsOneWidget);
        final errBody = tester.widget<Text>(errBodyFinder);
        expect(errBody.style?.color, lightTokens.text);
        expect(find.byKey(const ValueKey('error-card-code-pill')), findsOneWidget);
        expect(find.text('ERR_UPSTREAM_502'), findsOneWidget);
        expect(find.byKey(const ValueKey('error-card-tech-well')), findsOneWidget);
      }
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(tester, phoneLightKey, '$captureDir/phone_light.png');
      }

      // 2. Phone Dark (390px narrow screen)
      final phoneDarkKey = GlobalKey();
      await _pumpShowcaseScene(
        tester,
        brightness: Brightness.dark,
        logicalSize: const Size(390, 1360),
        boundaryKey: phoneDarkKey,
        wideSplit: false,
        suffix: 'phone-dark',
      );
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('tool-quick-diff-app/lib/ui/chat/turn_process_widget.dart')),
        findsOneWidget,
      );
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(tester, phoneDarkKey, '$captureDir/phone_dark.png');
      }

      // 3. iPad Dark (1180x820 wide layout with expanded 25-line Dart block + multi-language pills)
      final ipadDarkKey = GlobalKey();
      await _pumpShowcaseScene(
        tester,
        brightness: Brightness.dark,
        logicalSize: const Size(1180, 820),
        boundaryKey: ipadDarkKey,
        wideSplit: true,
        suffix: 'ipad-dark',
      );
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('tool-quick-diff-app/lib/ui/chat/turn_process_widget.dart')),
        findsOneWidget,
      );
      if (verifyUpgradedUi) {
        expect(find.byKey(const ValueKey('code-lang-pill-dart')), findsOneWidget);
        expect(find.byKey(const ValueKey('code-lang-pill-typescript')), findsOneWidget);
        expect(find.byKey(const ValueKey('code-lang-pill-bash')), findsOneWidget);
      }
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(tester, ipadDarkKey, '$captureDir/ipad_dark.png');
      }
    },
  );
}
