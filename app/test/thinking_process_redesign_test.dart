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
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/thinking_process_timeline.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';

bool _fontsLoaded = false;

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

  await loadSingle('Roboto', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('.AppleSystemUIFont', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemText', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemDisplay', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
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

Future<void> _captureBoundaryPng(WidgetTester tester, GlobalKey key, String path) async {
  await tester.runAsync(() async {
    final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    final f = File(path);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(data!.buffer.asUint8List());
  });
}

Map<String, dynamic> _mockToolDetailFor(String callId) {
  return switch (callId) {
    'tp-read-detail' => {
        'name': 'read_file',
        'status': 'ok',
        'args': {
          'file_path': 'app/lib/ui/chat/turn_process_widget.dart',
          'start_line': 4566,
          'end_line': 4620,
        },
        'argsText': 'file_path: app/lib/ui/chat/turn_process_widget.dart (L4566-L4620)',
        'outputText': 'class _TurnProcessBlock extends StatefulWidget {\n'
            '  // 思考过程时间轴与折叠摘要入口\n'
            '  final List<NormalizedStep> visibleSteps;\n'
            '}',
      },
    'tp-edit-1' => {
        'name': 'edit_file',
        'status': 'ok',
        'args': {
          'file_path': 'app/lib/ui/chat/turn_process_widget.dart',
          'old_string': 'decoration: ShapeDecoration(color: outerBg, shape: RoundedSuperellipseBorder(...))',
          'new_string': 'padding: const EdgeInsets.symmetric(vertical: 4.5, horizontal: 2)',
        },
        'outputText': '已更新 app/lib/ui/chat/turn_process_widget.dart（+18 -6）',
      },
    'tp-exec-1' => {
        'name': 'bash',
        'status': 'ok',
        'args': {
          'command': 'flutter test test/thinking_process_redesign_test.dart',
          'cwd': '/Users/cake/orca/workspaces/grassbag/app',
        },
        'stdout': '00:02 +12: All tests passed!',
        'outputText': '00:02 +12: All tests passed!',
        'exitCode': 0,
      },
    _ => const <String, dynamic>{},
  };
}

class _FakeThinkingController extends GrassBagController {
  @override
  Future<Map<String, dynamic>> loadToolDetail(String callId, {bool forceRefresh = false}) async {
    return _mockToolDetailFor(callId);
  }
}

Widget _sectionCaption(GrassBagTokens t, String label) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 8, top: 2),
    child: Row(
      children: [
        Container(
          width: 3,
          height: 11,
          decoration: BoxDecoration(
            color: t.primary.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(99),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.2,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.2,
            color: t.text3,
          ),
        ),
      ],
    ),
  );
}

Future<void> _pumpThinkingShowcase(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required String suffix,
  bool reduceMotion = true,
  bool highContrast = false,
  bool expandReadDetail = true,
  GlobalKey? captureKey,
}) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = const Size(860, 3600);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final container = ProviderContainer(
    overrides: [
      appProvider.overrideWith((_) => _FakeThinkingController()),
    ],
  );
  addTearDown(container.dispose);
  final ctrl = container.read(appProvider.notifier);
  ctrl.setGlassTier(tier);

  // State 1: Streaming / actively thinking
  final streamingTurn = NormalizedTurn(
    turnId: 'tp-live-$suffix',
    status: 'streaming',
    userMessage: NormalizedUserMessage(
      id: 'u-live',
      text: '帮我诊断一下思考过程卡片为什么看着又密又乱，并给出重构方案。',
      createdAt: DateTime.now().millisecondsSinceEpoch - 3200,
    ),
    steps: const [
      ToolStep(
        callId: 'tp-live-read',
        name: 'read_file',
        title: 'read_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: '320 lines',
        durationMs: 22,
      ),
      ReasoningStep(
        id: 'tp-live-reason',
        text: '先梳理当前 `_TurnProcessBlock` 展开后的视觉层级：\n'
            '1. 每个思考段落外面又包了一层带描边的大圆角卡片，卡片里还有顶栏胶囊、分割线与底栏胶囊。\n'
            '2. 每个普通只读工具步骤（读取文件、检索代码、编辑文件）又各自包了一层圆角方框与独立底色，连续出现时像一摞堆叠的格子。\n'
            '3. 应改为彻底去框化的光学发丝时间轴，让推理正文与工具步骤沿左侧细轨自然流淌。',
        collapsedPreview: '先梳理当前展开后的视觉层级',
      ),
    ],
  );

  // State 2: Expanded multi-step process (reasoning + read + grep + edit + expanded detail + PR #499 bash exec + error)
  final expandedTurn = NormalizedTurn(
    turnId: 'tp-exp-$suffix',
    status: 'completed',
    steps: const [
      ReasoningStep(
        id: 'tp-exp-reason',
        text: '重构目标聚焦在**去除方框套方框**，同时完整保留既有交互与 PR #499 命令卡片的精密质感：\n'
            '- 思考正文直接沿左侧极细时间轨排版，不再套外层大盒子与双分割线。\n'
            '- 只读与常规工具步改为单行轻量时间轴节点，点击后才平滑展开无硬框缩进详情。\n'
            '- `bash` 命令执行卡片保持单层微明度差质感，自然挂载于时间轨右侧，零双层外框。',
        collapsedPreview: '重构目标聚焦在去除方框套方框',
        durationMs: 3200,
      ),
      ToolStep(
        callId: 'tp-read-1',
        name: 'read_file',
        title: 'read_file · app/lib/theme/grassbag_theme.dart',
        status: 'ok',
        summary: '240 lines',
        durationMs: 18,
      ),
      ToolStep(
        callId: 'tp-grep-1',
        name: 'grep',
        title: 'grep · _StreamThreadRailPainter',
        status: 'ok',
        summary: '12 处引用',
        durationMs: 36,
      ),
      ToolStep(
        callId: 'tp-read-detail',
        name: 'read_file',
        title: 'read_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: 'L4566-4620',
        durationMs: 24,
      ),
      ToolStep(
        callId: 'tp-edit-1',
        name: 'edit_file',
        title: 'edit_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: '+18 -6',
        durationMs: 145,
      ),
      ToolStep(
        callId: 'tp-exec-1',
        name: 'bash',
        title: 'flutter test test/thinking_process_redesign_test.dart',
        status: 'ok',
        summary: 'exit 0',
        hasFullOutput: true,
        durationMs: 1420,
      ),
    ],
    assistantText: '已完成思考过程与内部步骤的去框化重塑，所有单测已通过。',
  );

  // State 3: Completed collapsed state + final answer
  final collapsedTurn = NormalizedTurn(
    turnId: 'tp-col-$suffix',
    status: 'completed',
    steps: const [
      ReasoningStep(
        id: 'tp-col-reason',
        text: '核对浅色、深色与三档材质下的对比度与可读性，确认完成态默认静默折叠。',
        collapsedPreview: '核对三档材质对比度',
        durationMs: 4800,
      ),
      ToolStep(
        callId: 'tp-col-1',
        name: 'read_file',
        title: 'read_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        durationMs: 19,
      ),
      ToolStep(
        callId: 'tp-col-2',
        name: 'grep',
        title: 'grep · thinking-expanded-card',
        status: 'ok',
        durationMs: 28,
      ),
      ToolStep(
        callId: 'tp-col-3',
        name: 'edit_file',
        title: 'edit_file · app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: '+96 -74',
        durationMs: 112,
      ),
      ToolStep(
        callId: 'tp-col-4',
        name: 'bash',
        title: 'flutter analyze',
        status: 'ok',
        summary: 'exit 0',
        durationMs: 1850,
      ),
      ToolStep(
        callId: 'tp-col-5',
        name: 'bash',
        title: 'flutter test',
        status: 'ok',
        summary: 'exit 0',
        durationMs: 2340,
      ),
    ],
    assistantText: '已将思考过程升级为无框光学发丝时间轴：完成后默认折叠为一行轻盈摘要，把视觉焦点完全交还给正式回答。',
  );

  // Expand State 2 process block + reasoning + (optionally) one lightweight tool detail
  ctrl.toggleTurnProcessFor(expandedTurn.stableKey, currentlyOpen: false);
  ctrl.toggleStepExpanded('tp-exp-reason');
  if (expandReadDetail) {
    ctrl.toggleStepExpanded('tp-read-detail');
  }

  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  final baseTheme = tokens.toMaterialTheme();
  final themed = baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamilyFallback: const ['HiraginoSansGB', 'ArialUnicode'],
    ),
  );

  final content = Container(
    width: 430,
    color: tokens.bgSolid,
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 18),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionCaption(tokens, '① 流式思考进行中'),
        TurnView(
          turn: streamingTurn,
          isLastTurn: false,
          onOpenTerminal: () {},
          onOpenHostSettings: () {},
        ),
        Divider(height: 16, thickness: 0.6, color: tokens.sep),
        _sectionCaption(tokens, '② 展开态：思考段落 + 读/搜/改/命令步骤'),
        TurnView(
          turn: expandedTurn,
          isLastTurn: false,
          onOpenTerminal: () {},
          onOpenHostSettings: () {},
        ),
        Divider(height: 16, thickness: 0.6, color: tokens.sep),
        _sectionCaption(tokens, '③ 已完成折叠态 + 正式回答'),
        TurnView(
          turn: collapsedTurn,
          isLastTurn: true,
          onOpenTerminal: () {},
          onOpenHostSettings: () {},
        ),
      ],
    ),
  );

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: themed,
        home: MediaQuery(
          data: MediaQueryData(
            size: const Size(430, 1800),
            devicePixelRatio: 2.0,
            disableAnimations: reduceMotion,
            highContrast: highContrast,
          ),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: Scaffold(
              backgroundColor: tokens.bgSolid,
              body: SingleChildScrollView(
                child: Align(
                  alignment: Alignment.topLeft,
                  child: captureKey != null
                      ? RepaintBoundary(key: captureKey, child: content)
                      : content,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  await tester.pump();
  await tester.pump(const Duration(milliseconds: 60));
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  const captureDir = String.fromEnvironment('THINKING_CAPTURE_DIR');
  const capturePrefix = String.fromEnvironment('THINKING_CAPTURE_PREFIX', defaultValue: 'after');
  const verifyRedesign = bool.fromEnvironment('THINKING_VERIFY', defaultValue: true);

  setUpAll(() async {
    await _loadRealMacOsFontsIfPresent();
  });

  if (captureDir.isNotEmpty) {
    testWidgets('capture 2x light and dark thinking process showcase', (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final mode = brightness == Brightness.dark ? 'dark' : 'light';
        final key = GlobalKey();
        await _pumpThinkingShowcase(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          suffix: 'cap-$mode',
          reduceMotion: false,
          captureKey: key,
        );
        await _captureBoundaryPng(tester, key, '$captureDir/${capturePrefix}_$mode.png');
        expect(tester.takeException(), isNull);
      }
    });
  }

  if (verifyRedesign) {
    test('ThinkingDiffDeltaText, formatCompactStepMeta, compactTimelineFileTarget & collapsed preview helpers', () {
      expect(ThinkingDiffDeltaText.matches('+18 -6'), isTrue);
      expect(ThinkingDiffDeltaText.matches('+12'), isTrue);
      expect(ThinkingDiffDeltaText.matches('-4'), isTrue);
      expect(ThinkingDiffDeltaText.matches('240 lines'), isFalse);
      expect(ThinkingDiffDeltaText.matches(''), isFalse);

      expect(formatCompactStepMeta('240 lines'), '240L');
      expect(formatCompactStepMeta('12 处引用'), '12 处');
      expect(formatCompactStepMeta('L4566-4620'), 'L4566');
      expect(
        compactTimelineFileTarget('app/lib/ui/chat/turn_process_widget.dart'),
        'turn_process_widget.dart',
      );
    });

    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in Brightness.values) {
        final mode = brightness == Brightness.dark ? 'dark' : 'light';
        testWidgets(
          'V2 frameless thinking timeline (${tier.name} / $mode): single header, zero nesting, 13px icons, detail sheen, PR #499 harmony & PC collapsed preview',
          (tester) async {
            await _pumpThinkingShowcase(
              tester,
              brightness: brightness,
              tier: tier,
              suffix: '${tier.name}-$mode',
              reduceMotion: true,
              expandReadDetail: true,
            );
            expect(tester.takeException(), isNull);

            // 1. Live streaming state: breathing header + pure Alpha ShaderMask fade + NO nested "思考中"
            expect(find.text('正在深度思考…'), findsOneWidget);
            expect(find.text('思考中'), findsNothing);
            final liveTicker = find.byKey(const ValueKey('thinking-live-ticker'));
            expect(liveTicker, findsOneWidget);
            final shaderMasks = find.descendant(
              of: liveTicker,
              matching: find.byType(ShaderMask),
            );
            expect(shaderMasks, findsOneWidget);
            final mask = tester.widget<ShaderMask>(shaderMasks);
            expect(mask.blendMode, BlendMode.dstIn);

            // 2. Optical hairline timeline rail is mounted via ThinkingTimelineRailPainter
            final railPaints = tester
                .widgetList<CustomPaint>(find.byType(CustomPaint))
                .where((cp) => cp.painter is ThinkingTimelineRailPainter)
                .toList();
            expect(railPaints, isNotEmpty);

            // 3. Expanded review: single top header, ZERO nested "深度思考" / "思考详情" / "收起思考" / "已连续探索" / "收起思考与过程"
            expect(find.text('已思考 3.2s · 5 步'), findsOneWidget);
            expect(find.textContaining('深度思考 ·'), findsNothing);
            expect(find.text('深度思考'), findsNothing);
            expect(find.text('思考详情'), findsNothing);
            expect(find.text('收起思考'), findsNothing);
            expect(find.text('收起思考与过程'), findsNothing);
            expect(find.textContaining('已连续探索'), findsNothing);

            final expandedThink = find.byKey(const ValueKey('thinking-expanded-card'));
            expect(expandedThink, findsOneWidget);
            expect(
              find.descendant(of: expandedThink, matching: find.byType(Divider)),
              findsNothing,
            );

            // 4. Lightweight tools: flat 26px micro-index rows with bespoke 13px icons + zero-shadow rail keys
            for (final id in ['tp-live-read', 'tp-read-1', 'tp-grep-1', 'tp-read-detail', 'tp-edit-1']) {
              expect(find.byKey(ValueKey('tool-frameless-$id')), findsOneWidget);
              final railNode = find.byKey(ValueKey('tool-rail-$id'));
              expect(railNode, findsOneWidget);
              final deco = tester.widget<DecoratedBox>(railNode).decoration as BoxDecoration;
              expect(deco.boxShadow, isNull);
            }
            expect(find.byType(ThinkingStepIconNode), findsAtLeastNWidgets(5));

            // Clean basenames & compact metadata + emerald/coral diff delta
            expect(find.text('grassbag_theme.dart'), findsOneWidget);
            expect(find.text('240L · 18ms'), findsOneWidget);
            expect(find.text('12 处 · 36ms'), findsOneWidget);
            expect(find.text('+18'), findsOneWidget);
            expect(find.text('-6'), findsOneWidget);

            // Expanded lightweight detail well: ThinkingDetailWellSurface with concentric rounded superellipse
            final detailWell = find.byKey(const ValueKey('tool-detail-well-tp-read-detail'));
            expect(detailWell, findsOneWidget);
            expect(
              find.descendant(of: detailWell, matching: find.byType(ThinkingDetailWellSurface)),
              findsOneWidget,
            );
            expect(
              find.text('app/lib/ui/chat/turn_process_widget.dart · L4566-4620'),
              findsOneWidget,
            );

            // 5. PR #499 code execution card harmonizes on timeline without double-box nesting
            expect(find.byKey(const ValueKey('tool-frameless-tp-exec-1')), findsNothing);
            expect(find.byKey(const ValueKey('tool-rail-tp-exec-1')), findsOneWidget);
            expect(find.textContaining('flutter test'), findsOneWidget);

            // 6. Completed collapsed state: FULL COLLAPSE to clean single line (zero preview lines underneath!)
            expect(find.text('已思考 4.8s · 5 步'), findsOneWidget);
            expect(
              find.byKey(ValueKey('process-live-preview-tp-col-${tier.name}-$mode')),
              findsNothing,
            );
            expect(
              find.textContaining('核对浅色、深色与三档材质下的对比度与可读性'),
              findsNothing,
            );
            expect(
              find.textContaining('已将思考过程升级为无框光学发丝时间轴', findRichText: true),
              findsOneWidget,
            );
          },
        );
      }
    }

    testWidgets(
      'V3 lifecycle: collapsing mid-stream shows 1-2 line live micro-preview, completed turn stays fully collapsed to 1 line and expands on tap, highContrast & tool taps work cleanly',
      (tester) async {
        await _pumpThinkingShowcase(
          tester,
          brightness: Brightness.light,
          tier: GrassBagGlassTier.liquid,
          suffix: 'hc-tap',
          reduceMotion: true,
          highContrast: true,
          expandReadDetail: false,
        );
        expect(tester.takeException(), isNull);

        // High-contrast timeline rail disables fadeEnds for maximum legibility
        final railPainters = tester
            .widgetList<CustomPaint>(find.byType(CustomPaint))
            .map((cp) => cp.painter)
            .whereType<ThinkingTimelineRailPainter>()
            .toList();
        expect(railPainters, isNotEmpty);
        expect(railPainters.every((p) => !p.fadeEnds), isTrue);

        // 1. Collapse State 1 mid-stream -> reveals compact 1-2 line live micro-preview!
        final liveHeader = find.text('正在深度思考…');
        expect(liveHeader, findsOneWidget);
        await tester.tap(liveHeader);
        await tester.pump();
        final livePreview = find.byKey(const ValueKey('process-live-preview-tp-live-hc-tap'));
        expect(livePreview, findsOneWidget);
        expect(
          find.descendant(
            of: livePreview,
            matching: find.textContaining('光学发丝时间轴'),
          ),
          findsOneWidget,
        );

        // 2. State 3 completed turn is completely collapsed to 1 clean line -> 1 tap expands full timeline!
        final completedHeader = find.text('已思考 4.8s · 5 步');
        expect(completedHeader, findsOneWidget);
        expect(find.byKey(const ValueKey('tool-frameless-tp-col-1')), findsNothing);
        await tester.ensureVisible(completedHeader);
        await tester.pump();
        await tester.tap(completedHeader);
        await tester.pump();
        expect(find.byKey(const ValueKey('tool-frameless-tp-col-1')), findsOneWidget);

        // 3. Tap edit step in State 2 to expand detail well and verify crisp highContrast outline + diff preview
        final editRow = find.byKey(const ValueKey('tool-frameless-tp-edit-1'));
        expect(editRow, findsOneWidget);
        await tester.ensureVisible(editRow);
        await tester.pump();
        await tester.tap(editRow);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));

        final editWell = find.byKey(const ValueKey('tool-detail-well-tp-edit-1'));
        expect(editWell, findsOneWidget);
        final wellContainer = tester.widget<Container>(
          find.descendant(of: editWell, matching: find.byType(Container)).first,
        );
        final wellShape = (wellContainer.decoration! as ShapeDecoration).shape
            as RoundedSuperellipseBorder;
        expect(wellShape.side, isNot(BorderSide.none));
        expect(wellShape.side.width, closeTo(0.85, 0.01));
        expect(find.text('改动预览'), findsOneWidget);

        // 4. Tap PR #499 bash card to verify interactive expansion still works cleanly
        final execRow = find.textContaining('flutter test').first;
        await tester.ensureVisible(execRow);
        await tester.pump();
        await tester.tap(execRow);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.textContaining('All tests passed!'), findsOneWidget);
        expect(find.text('打开终端'), findsOneWidget);
      },
    );
  }
}
